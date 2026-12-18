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

  defp response(channel, {:command, %{fields: fields}}), do: {:ok, channel, fields || %{}}
  defp response(channel, {:status, %{status: 0}}), do: {:ok, channel, %{}}
  defp response(_channel, {:status, status}), do: {:error, {:status, status}}
end
