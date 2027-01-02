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
  typed TLV values, such as `%{0 => {:uint, 60}}`, or `nil` for fieldless
  commands.

  Returns `{:ok, fields}`, which are empty for commands that answer with a
  status only, or `{:error, reason}`.
  """
  def invoke(session, endpoint, cluster, command, fields \\ nil) do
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
  def invoke_request(endpoint, cluster, command, fields \\ nil) do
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
  Writes `value` (a tagged TLV tuple such as `{:int, 2100}` or `{:uint, 4}`)
  to `attribute` of `cluster` on `endpoint`.

  Returns `:ok` or `{:error, reason}`.
  """
  def write(session, endpoint, cluster, attribute, value) do
    exchange_id = Channel.new_exchange_id()
    request = write_request(endpoint, cluster, attribute, value)

    with {:ok, reply} <-
           Session.request(session, exchange_id, :interaction_model, :write_request, request),
         :ok <- Session.acknowledge(session, exchange_id) do
      write_result(reply)
    end
  end

  @doc """
  The payload of a `:write_request` for one attribute, omitting `DataVersion`
  (tag 0) so the write is unconditional.
  """
  def write_request(endpoint, cluster, attribute, value) do
    MatterEx.TLV.encode(%{
      0 => {:bool, false},
      1 => {:bool, false},
      2 =>
        {:array,
         [
           {:struct,
            %{
              1 =>
                {:list,
                 %{
                   2 => {:uint, endpoint},
                   3 => {:uint, cluster},
                   4 => {:uint, attribute}
                 }},
              2 => value
            }}
         ]},
      0xFF => {:uint, 11}
    })
  end

  @doc "Reads the device's answer to a `write_request/4`: `:ok` or `{:error, reason}`."
  def write_result(%{opcode: opcode, payload: payload}) do
    case {opcode, IM.decode(opcode, payload)} do
      {:write_response, {:ok, %IM.WriteResponse{write_responses: [%{status: 0}]}}} ->
        :ok

      {:write_response, {:ok, %IM.WriteResponse{write_responses: [%{status: status}]}}} ->
        {:error, {:status, status}}

      {:status_response, {:ok, %IM.StatusResponse{status: status}}} ->
        {:error, {:status, status}}

      {_opcode, other} ->
        Logger.warning(
          "Matter write received unexpected reply: opcode=#{inspect(opcode)} decoded=#{inspect(other)}"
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
  Subscribes to attributes and optional events. Each attribute path is a map
  with `:endpoint`, `:cluster` and `:attribute`; leaving one out means all of
  them (a wildcard). Each event path may include `:endpoint`, `:cluster`,
  `:event` and `:is_urgent`. The device reports attribute values now, then
  whenever they change, and at least every `max_interval` seconds so we know
  it is still there.

  Returns `{:ok, values, %{subscription_id: id, max_interval: s}}`,
  where `values` is `%{{endpoint, cluster, attribute} => value}`. Attributes
  the device cannot read for us are left out. Historical events in priming
  reports are ignored so restarts never replay old events. Later reports
  arrive on exchanges the device starts; see `report/3`.
  """
  def subscribe(session, paths, min_interval, max_interval, event_paths \\ []) do
    request = subscribe_request(paths, event_paths, min_interval, max_interval)
    exchange_id = Channel.new_exchange_id()

    with {:ok, reply} <-
           Session.request(session, exchange_id, :interaction_model, :subscribe_request, request) do
      collect(session, exchange_id, reply, %{})
    end
  end

  @doc "The payload of a `:subscribe_request` with optional event request paths."
  def subscribe_request(attribute_paths, event_paths, min_interval, max_interval) do
    map = %{
      # Ends earlier subscriptions of ours, such as one from before a reconnect.
      0 => {:bool, false},
      1 => {:uint, min_interval},
      2 => {:uint, max_interval},
      7 => {:bool, true},
      0xFF => {:uint, 11}
    }

    map =
      if attribute_paths != [] do
        Map.put(map, 3, {:array, Enum.map(attribute_paths, &{:list, encode_attribute_path(&1)})})
      else
        map
      end

    map =
      if event_paths != [] do
        Map.put(map, 4, {:array, Enum.map(event_paths, &{:list, encode_event_path(&1)})})
      else
        map
      end

    MatterEx.TLV.encode(map)
  end

  @doc """
  Reads a report the device sent for a subscription, on an exchange it
  started. A long one comes in several messages, so `values` and `events` hold
  what the ones before it on the exchange gave.

  Returns `{:ok, report}`, where `report` has the `:subscription_id`, the
  `:values` and `:events` so far, whether there is `:more?` to come, and the
  `:answer` to send as a `:status_response`, nil when an acknowledgement is
  enough.
  """
  def report(message, values \\ %{}, events \\ [])

  def report(%{opcode: :report_data, payload: payload}, values, events) do
    case IM.decode(:report_data, payload) do
      {:ok, %IM.ReportData{} = report} ->
        new_events =
          for {:data, ev} <- report.event_reports do
            %{
              endpoint: ev.path[:endpoint],
              cluster: ev.path[:cluster],
              event: ev.path[:event],
              event_number: ev.event_number,
              data: ev.data || %{}
            }
          end

        {:ok,
         %{
           subscription_id: report.subscription_id,
           values: Enum.reduce(report.attribute_reports, values, &put_value/2),
           events: events ++ new_events,
           more?: report.more_chunked_messages,
           answer: if(not report.suppress_response, do: ok())
         }}

      error ->
        Logger.warning("Matter report_data failed to decode: #{inspect(error)}")
        {:error, :unexpected_response}
    end
  end

  def report(message, _values, _events) do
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

  defp collect_read(session, exchange_id, %{opcode: :status_response} = reply, _values),
    do: decode_status_response(session, exchange_id, reply, "read")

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

  defp collect(session, exchange_id, %{opcode: :status_response} = reply, _values),
    do: decode_status_response(session, exchange_id, reply, "subscribe")

  defp collect(session, exchange_id, reply, _values) do
    :ok = Session.acknowledge(session, exchange_id)

    Logger.warning(
      "Matter subscribe received unexpected reply: opcode=#{inspect(Map.get(reply, :opcode))}"
    )

    {:error, :unexpected_response}
  end

  defp decode_status_response(session, exchange_id, reply, phase) do
    :ok = Session.acknowledge(session, exchange_id)

    case IM.decode(:status_response, reply.payload) do
      {:ok, %IM.StatusResponse{status: status}} ->
        {:error, {:status, status}}

      error ->
        Logger.warning("Matter #{phase} status_response failed to decode: #{inspect(error)}")
        {:error, :unexpected_response}
    end
  end

  defp ok, do: IM.encode(%IM.StatusResponse{status: 0})

  defp encode_attribute_path(path) do
    map = %{}
    map = if path[:endpoint] != nil, do: Map.put(map, 2, {:uint, path.endpoint}), else: map
    map = if path[:cluster] != nil, do: Map.put(map, 3, {:uint, path.cluster}), else: map
    map = if path[:attribute] != nil, do: Map.put(map, 4, {:uint, path.attribute}), else: map
    map
  end

  defp encode_event_path(path) do
    map = %{}
    map = if path[:endpoint] != nil, do: Map.put(map, 1, {:uint, path.endpoint}), else: map
    map = if path[:cluster] != nil, do: Map.put(map, 2, {:uint, path.cluster}), else: map
    map = if path[:event] != nil, do: Map.put(map, 3, {:uint, path.event}), else: map
    map = if path[:is_urgent] != nil, do: Map.put(map, 4, {:bool, path.is_urgent}), else: map
    map
  end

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
