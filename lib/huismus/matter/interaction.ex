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
           Channel.request(channel, exchange_id, :interaction_model, :read_request, request) do
      collect(channel, exchange_id, reply, %{})
    end
  end

  # A large answer comes in chunks; each one but the last wants a status back.
  defp collect(channel, exchange_id, %{opcode: :report_data, payload: payload}, values) do
    case IM.decode(:report_data, payload) do
      {:ok, %IM.ReportData{} = report} ->
        values = Enum.reduce(report.attribute_reports, values, &put_value/2)

        if report.more_chunked_messages do
          status = IM.encode(%IM.StatusResponse{status: 0})

          with {:ok, channel, reply} <-
                 Channel.request(
                   channel,
                   exchange_id,
                   :interaction_model,
                   :status_response,
                   status
                 ) do
            collect(channel, exchange_id, reply, values)
          end
        else
          {:ok, Channel.acknowledge(channel, exchange_id), values}
        end

      _ ->
        {:error, :unexpected_response}
    end
  end

  defp collect(_channel, _exchange_id, %{opcode: :status_response, payload: payload}, _values) do
    case IM.decode(:status_response, payload) do
      {:ok, %IM.StatusResponse{status: status}} -> {:error, {:status, status}}
      _ -> {:error, :unexpected_response}
    end
  end

  defp collect(_channel, _exchange_id, _reply, _values), do: {:error, :unexpected_response}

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
