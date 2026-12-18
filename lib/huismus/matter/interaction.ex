defmodule Huismus.Matter.Interaction do
  @moduledoc """
  Interaction Model requests to a device over an established session.
  """

  alias Huismus.Matter.Channel
  alias MatterEx.IM

  @doc """
  Invokes `command` of `cluster` on `endpoint`. `fields` maps context tags to
  typed TLV values, such as `%{0 => {:uint, 60}}`.

  Returns the response fields, which are empty for commands that answer with
  a status only.
  """
  def invoke(%Channel{} = channel, endpoint, cluster, command, fields \\ %{}) do
    request = %IM.InvokeRequest{
      invoke_requests: [
        %{path: %{endpoint: endpoint, cluster: cluster, command: command}, fields: fields}
      ]
    }

    exchange_id = Channel.new_exchange_id()

    with {:ok, channel, reply} <-
           Channel.request(
             channel,
             exchange_id,
             :interaction_model,
             :invoke_request,
             IM.encode(request)
           ) do
      channel = Channel.acknowledge(channel, exchange_id)

      case {reply.opcode, IM.decode(reply.opcode, reply.payload)} do
        {:invoke_response, {:ok, %IM.InvokeResponse{invoke_responses: [response]}}} ->
          response(channel, response)

        {:status_response, {:ok, %IM.StatusResponse{status: status}}} ->
          {:error, {:status, status}}

        _other ->
          {:error, :unexpected_response}
      end
    end
  end

  @doc """
  Reads attributes. Each path is a map with `:endpoint`, `:cluster` and
  `:attribute`; leaving one out reads it everywhere (a wildcard).

  Returns `%{{endpoint, cluster, attribute} => value}`. Attributes the device
  cannot read for us are left out.
  """
  def read(%Channel{} = channel, paths) do
    request = IM.encode(%IM.ReadRequest{attribute_paths: paths})
    exchange_id = Channel.new_exchange_id()

    with {:ok, channel, reply} <-
           Channel.request(channel, exchange_id, :interaction_model, :read_request, request),
         {:ok, channel, values, nil} <- collect(channel, exchange_id, :read, reply, %{}) do
      {:ok, channel, values}
    end
  end

  @doc """
  Subscribes to attributes, given as for `read/2`. The device reports their
  values now, then whenever they change, and at least every `max_interval`
  seconds so we know it is still there.

  Returns `{:ok, channel, values, %{subscription_id: id, max_interval: s}}`.
  Later reports arrive on exchanges the device starts; see `report/2`.
  """
  def subscribe(%Channel{} = channel, paths, min_interval, max_interval) do
    request =
      IM.encode(%IM.SubscribeRequest{
        attribute_paths: paths,
        min_interval: min_interval,
        max_interval: max_interval,
        # Ends earlier subscriptions of ours, such as one from before a reconnect.
        keep_subscriptions: false
      })

    exchange_id = Channel.new_exchange_id()

    with {:ok, channel, reply} <-
           Channel.request(channel, exchange_id, :interaction_model, :subscribe_request, request) do
      collect(channel, exchange_id, :subscribe, reply, %{})
    end
  end

  @doc """
  Answers a report the device sent for a subscription, on an exchange it
  started. Returns `{:ok, channel, subscription_id, values}`.
  """
  def report(%Channel{} = channel, %{opcode: :report_data, payload: payload} = message) do
    case IM.decode(:report_data, payload) do
      {:ok, %IM.ReportData{} = report} ->
        values = Enum.reduce(report.attribute_reports, %{}, &put_value/2)

        channel =
          if report.suppress_response,
            do: Channel.acknowledge(channel, message.exchange_id, false),
            else: Channel.respond(channel, message, :interaction_model, :status_response, ok())

        {:ok, channel, report.subscription_id, values}

      _ ->
        {:error, :unexpected_response}
    end
  end

  def report(%Channel{}, _message), do: {:error, :unexpected_message}

  # The device answers in ReportData chunks; each but the last wants a status
  # back. A subscription also wants one after the last, and then confirms.
  defp collect(channel, exchange_id, mode, %{opcode: :report_data, payload: payload}, values) do
    case IM.decode(:report_data, payload) do
      {:ok, %IM.ReportData{} = report} ->
        values = Enum.reduce(report.attribute_reports, values, &put_value/2)

        cond do
          report.more_chunked_messages or mode == :subscribe ->
            with {:ok, channel, reply} <-
                   Channel.request(
                     channel,
                     exchange_id,
                     :interaction_model,
                     :status_response,
                     ok()
                   ) do
              collect(channel, exchange_id, mode, reply, values)
            end

          report.suppress_response ->
            {:ok, Channel.acknowledge(channel, exchange_id), values, nil}

          true ->
            ours = %{exchange_id: exchange_id, initiator: false}

            {:ok, Channel.respond(channel, ours, :interaction_model, :status_response, ok()),
             values, nil}
        end

      _ ->
        {:error, :unexpected_response}
    end
  end

  defp collect(channel, exchange_id, :subscribe, %{opcode: :subscribe_response} = reply, values) do
    case IM.decode(:subscribe_response, reply.payload) do
      {:ok, %IM.SubscribeResponse{subscription_id: id, max_interval: max_interval}} ->
        {:ok, Channel.acknowledge(channel, exchange_id), values,
         %{subscription_id: id, max_interval: max_interval}}

      _ ->
        {:error, :unexpected_response}
    end
  end

  defp collect(_channel, _exchange_id, _mode, %{opcode: :status_response} = reply, _values) do
    case IM.decode(:status_response, reply.payload) do
      {:ok, %IM.StatusResponse{status: status}} -> {:error, {:status, status}}
      _ -> {:error, :unexpected_response}
    end
  end

  defp collect(_channel, _exchange_id, _mode, _reply, _values),
    do: {:error, :unexpected_response}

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

  defp response(channel, {:command, %{fields: fields}}), do: {:ok, channel, fields || %{}}
  defp response(channel, {:status, %{status: 0}}), do: {:ok, channel, %{}}
  defp response(_channel, {:status, status}), do: {:error, {:status, status}}
end
