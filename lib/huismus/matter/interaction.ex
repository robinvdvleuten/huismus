defmodule Huismus.Matter.Interaction do
  @moduledoc """
  Interaction Model requests to a device over an established `Huismus.Matter.Session`.
  """

  require Logger

  alias Huismus.Matter.{Channel, Session}
  alias MatterEx.IM
  alias MatterEx.IM.Status

  @doc """
  Invokes `command` of `cluster` on `endpoint`. `fields` maps context tags to
  typed TLV values, such as `%{0 => {:uint, 60}}`.

  Returns `{:ok, fields}`, which are empty for commands that answer with a
  status only, or `{:error, reason}`.
  """
  def invoke(session, endpoint, cluster, command, fields) do
    exchange_id = Channel.new_exchange_id()
    request = invoke_request(endpoint, cluster, command, fields)

    with {:ok, reply} <-
           Session.request(session, exchange_id, :interaction_model, :invoke_request, request),
         :ok <- Session.acknowledge(session, exchange_id),
         {:ok, fields} <- invoke_result(reply) do
      {:ok, fields}
    end
  end

  @doc "The payload of an `:invoke_request` for one command, as `invoke/5` sends it."
  def invoke_request(endpoint, cluster, command, fields) do
    IM.encode(%IM.InvokeRequest{
      invoke_requests: [
        %{path: %{endpoint: endpoint, cluster: cluster, command: command}, fields: fields}
      ]
    })
  end

  @doc """
  Reads the device's answer to an `invoke_request/4`: `{:ok, fields}`, with
  empty fields for a command that answers with a status only, or
  `{:error, reason}`.
  """
  def invoke_result(%{opcode: opcode, payload: payload}) do
    case {opcode, IM.decode(opcode, payload)} do
      {:invoke_response, {:ok, %IM.InvokeResponse{invoke_responses: [response]}}} ->
        response(response)

      {:status_response, {:ok, %IM.StatusResponse{status: status}}} ->
        {:error, {:status, status}}

      {_opcode, other} ->
        Logger.warning(
          "Matter invoke received unexpected reply: opcode=#{inspect(opcode)} decoded=#{inspect(other)}"
        )

        {:error, :unexpected_response}
    end
  end

  @doc """
  Reads attributes once with a `ReadRequest`. Returns `{:ok, values}` where
  `values` is `%{{endpoint, cluster, attribute} => value}`.
  """
  def read(session, paths) do
    request = IM.encode(%IM.ReadRequest{attribute_paths: paths})
    exchange_id = Channel.new_exchange_id()

    with {:ok, reply} <-
           Session.request(session, exchange_id, :interaction_model, :read_request, request) do
      collect_read(session, exchange_id, reply, %{})
    end
  end

  @doc "Encoded `StatusResponse(INVALID_SUBSCRIPTION)` for unknown subscription ids."
  def invalid_subscription,
    do: IM.encode(%IM.StatusResponse{status: Status.status_code(:invalid_subscription)})

  @doc """
  Subscribes to attributes. Each path is a map with `:endpoint`, `:cluster`
  and `:attribute`; leaving one out means all of them (a wildcard). The device
  reports their values now, then whenever they change, and at least every
  `max_interval` seconds so we know it is still there.

  Returns `{:ok, values, %{subscription_id: id, max_interval: s}}`,
  where `values` is `%{{endpoint, cluster, attribute} => value}`. Attributes
  the device cannot read for us are left out. Later reports arrive on exchanges
  the device starts; see `report/2`.
  """
  def subscribe(session, paths, min_interval, max_interval) do
    request =
      IM.encode(%IM.SubscribeRequest{
        attribute_paths: paths,
        min_interval: min_interval,
        max_interval: max_interval,
        # Ends earlier subscriptions of ours, such as one from before a reconnect.
        keep_subscriptions: false
      })

    exchange_id = Channel.new_exchange_id()

    with {:ok, reply} <-
           Session.request(session, exchange_id, :interaction_model, :subscribe_request, request) do
      collect(session, exchange_id, reply, %{})
    end
  end

  @doc """
  Reads a report the device sent for a subscription, on an exchange it
  started. A long one comes in several messages, so `values` holds what the
  ones before it on the exchange gave.

  Returns `{:ok, report}`, where `report` has the `:subscription_id`, the
  `:values` so far, whether there is `:more?` to come, and the `:answer` to
  send as a `:status_response`, nil when an acknowledgement is enough.
  """
  def report(message, values \\ %{})

  def report(%{opcode: :report_data, payload: payload}, values) do
    case IM.decode(:report_data, payload) do
      {:ok, %IM.ReportData{} = report} ->
        {:ok,
         %{
           subscription_id: report.subscription_id,
           values: Enum.reduce(report.attribute_reports, values, &put_value/2),
           more?: report.more_chunked_messages,
           answer: if(not report.suppress_response, do: ok())
         }}

      error ->
        Logger.warning("Matter report_data failed to decode: #{inspect(error)}")
        {:error, :unexpected_response}
    end
  end

  def report(message, _values) do
    Logger.warning(
      "Matter subscription received unexpected message: opcode=#{inspect(Map.get(message, :opcode))}"
    )

    {:error, :unexpected_message}
  end

  defp collect_read(session, exchange_id, %{opcode: :report_data} = message, values) do
    with {:ok, report} <- report(message, values) do
      if report.more? do
        with {:ok, reply} <-
               Session.request(session, exchange_id, :interaction_model, :status_response, ok()),
             do: collect_read(session, exchange_id, reply, report.values)
      else
        :ok = Session.acknowledge(session, exchange_id)
        {:ok, report.values}
      end
    end
  end

  defp collect_read(session, exchange_id, %{opcode: :status_response} = reply, _values) do
    :ok = Session.acknowledge(session, exchange_id)

    case IM.decode(:status_response, reply.payload) do
      {:ok, %IM.StatusResponse{status: status}} ->
        {:error, {:status, status}}

      error ->
        Logger.warning("Matter read status_response failed to decode: #{inspect(error)}")
        {:error, :unexpected_response}
    end
  end

  defp collect_read(session, exchange_id, reply, _values) do
    :ok = Session.acknowledge(session, exchange_id)

    Logger.warning(
      "Matter read received unexpected reply: opcode=#{inspect(Map.get(reply, :opcode))}"
    )

    {:error, :unexpected_response}
  end

  # The device answers in ReportData chunks, each wanting a status back, and
  # then confirms the subscription.
  defp collect(session, exchange_id, %{opcode: :report_data} = message, values) do
    with {:ok, report} <- report(message, values),
         {:ok, reply} <-
           Session.request(session, exchange_id, :interaction_model, :status_response, ok()),
         do: collect(session, exchange_id, reply, report.values)
  end

  defp collect(session, exchange_id, %{opcode: :subscribe_response} = reply, values) do
    case IM.decode(:subscribe_response, reply.payload) do
      {:ok, %IM.SubscribeResponse{subscription_id: id, max_interval: max_interval}} ->
        :ok = Session.acknowledge(session, exchange_id)
        {:ok, values, %{subscription_id: id, max_interval: max_interval}}

      error ->
        :ok = Session.acknowledge(session, exchange_id)
        Logger.warning("Matter subscribe_response failed to decode: #{inspect(error)}")
        {:error, :unexpected_response}
    end
  end

  defp collect(session, exchange_id, %{opcode: :status_response} = reply, _values) do
    :ok = Session.acknowledge(session, exchange_id)

    case IM.decode(:status_response, reply.payload) do
      {:ok, %IM.StatusResponse{status: status}} ->
        {:error, {:status, status}}

      error ->
        Logger.warning("Matter subscribe status_response failed to decode: #{inspect(error)}")
        {:error, :unexpected_response}
    end
  end

  defp collect(session, exchange_id, reply, _values) do
    :ok = Session.acknowledge(session, exchange_id)

    Logger.warning(
      "Matter subscribe received unexpected reply: opcode=#{inspect(Map.get(reply, :opcode))}"
    )

    {:error, :unexpected_response}
  end

  defp ok, do: IM.encode(%IM.StatusResponse{status: 0})

  # A list split over chunks arrives as the list, then one item at a time.
  # shortcut: that cannot tell an appended item from a new value that is
  # itself a list; fine for the lists Huismus reads now.
  defp put_value({:data, %{path: path, value: value}}, values) do
    key = {path[:endpoint], path[:cluster], path[:attribute]}

    Map.update(values, key, value, fn
      list when is_list(list) and not is_list(value) -> list ++ [value]
      _old -> value
    end)
  end

  defp put_value({:status, _status}, values), do: values

  defp response({:command, %{fields: fields}}), do: {:ok, fields || %{}}
  defp response({:status, %{status: 0}}), do: {:ok, %{}}
  defp response({:status, status}), do: {:error, {:status, status}}
end
