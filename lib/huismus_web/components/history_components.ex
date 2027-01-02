defmodule HuismusWeb.HistoryComponents do
  @moduledoc """
  Server-rendered inline SVG sparklines and bar charts for bounded sensor
  history on device pages.
  """
  use HuismusWeb, :html

  alias HuismusWeb.Capability

  attr :device, :map, required: true
  attr :history, :map, required: true
  attr :range, :atom, values: [:day, :week], required: true

  @doc "Renders recorded history sparklines for `device`, if any exist."
  def history_section(assigns) do
    entries =
      for cap <- assigns.device.capabilities,
          series = Map.get(assigns.history, cap.key),
          series != nil,
          do: {cap, series}

    assigns = assign(assigns, :entries, entries)

    ~H"""
    <section
      :if={@entries != []}
      id="device-history"
      class="space-y-3 rounded-box border border-base-300 p-4 text-sm"
    >
      <div class="flex items-center justify-between gap-2">
        <h2 class="font-semibold">{gettext("History")}</h2>
        <div class="flex items-center gap-1" role="group" aria-label={gettext("Time range")}>
          <button
            id="history-range-day"
            type="button"
            phx-click="history_range"
            phx-value-range="day"
            aria-pressed={to_string(@range == :day)}
            class={[
              "btn btn-xs",
              if(@range == :day, do: "btn-primary btn-soft", else: "btn-ghost")
            ]}
          >
            {gettext("24h")}
          </button>
          <button
            id="history-range-week"
            type="button"
            phx-click="history_range"
            phx-value-range="week"
            aria-pressed={to_string(@range == :week)}
            class={[
              "btn btn-xs",
              if(@range == :week, do: "btn-primary btn-soft", else: "btn-ghost")
            ]}
          >
            {gettext("7d")}
          </button>
        </div>
      </div>

      <div class="divide-y divide-base-300">
        <div :for={{cap, series} <- @entries} id={"history-#{cap.key}"} class="space-y-1.5 py-2.5">
          <div class="flex flex-wrap items-baseline justify-between gap-x-4">
            <span class="font-medium">{Capability.name(cap.kind)}</span>
            <span id={"history-summary-#{cap.key}"} class="text-xs text-base-content/70 tabular-nums">
              {summary_text(cap.kind, series)}
            </span>
          </div>

          <%= if series.state_class == :measurement do %>
            <.sparkline
              id={"sparkline-#{cap.key}"}
              series={series}
              label={sparkline_label(cap.kind, series, @range)}
            />
          <% else %>
            <.bar_sparkline
              id={"sparkline-#{cap.key}"}
              series={series}
              label={bar_label(cap.kind, series, @range)}
            />
          <% end %>

          <div
            class="flex justify-between text-[11px] text-base-content/60 tabular-nums"
            aria-hidden="true"
          >
            <span>{if @range == :day, do: gettext("-24h"), else: gettext("-7d")}</span>
            <span>{gettext("now")}</span>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :series, :map, required: true
  attr :label, :string, required: true

  defp sparkline(assigns) do
    %{points: points, min: lo, max: hi, window: window, now: now, gap_threshold: gap} =
      assigns.series

    start_unix = now - window

    x_fn = fn t ->
      ratio = (t - start_unix) / window
      ratio |> max(0.0) |> min(1.0) |> Kernel.*(240.0)
    end

    y_fn = fn v ->
      if hi == lo do
        28.0
      else
        50.0 - (v - lo) / (hi - lo) * 44.0
      end
    end

    segments =
      points
      |> Enum.chunk_while(
        [],
        fn
          {t, _} = p, [{prev_t, _} | _] = acc when t - prev_t > gap ->
            {:cont, Enum.reverse(acc), [p]}

          p, acc ->
            {:cont, [p | acc]}
        end,
        fn
          [] -> {:cont, []}
          acc -> {:cont, Enum.reverse(acc), []}
        end
      )
      |> Enum.map(fn segment ->
        coords = Enum.map(segment, fn {t, v} -> {x_fn.(t), y_fn.(v)} end)

        case coords do
          [{x, y}] -> {:dot, x, y}
          many -> {:path, area_paths(many, 54.0)}
        end
      end)

    assigns = assign(assigns, :segments, segments)

    ~H"""
    <svg
      id={@id}
      viewBox="0 0 240 56"
      preserveAspectRatio="none"
      class="block h-14 w-full overflow-visible"
      role="img"
      aria-label={@label}
    >
      <line
        x1="0"
        x2="240"
        y1="54"
        y2="54"
        class="stroke-base-300"
        stroke-width="1"
        vector-effect="non-scaling-stroke"
      />
      <%= for segment <- @segments do %>
        <%= case segment do %>
          <% {:path, %{area: area, line: line}} -> %>
            <path d={area} class="fill-primary/12" />
            <path
              d={line}
              class="fill-none stroke-primary"
              stroke-width="1.75"
              stroke-linejoin="round"
              stroke-linecap="round"
              vector-effect="non-scaling-stroke"
            />
          <% {:dot, x, y} -> %>
            <line
              x1={fmt(x)}
              x2={fmt(x)}
              y1={fmt(y)}
              y2={fmt(y)}
              class="stroke-primary"
              stroke-width="5"
              stroke-linecap="round"
              vector-effect="non-scaling-stroke"
            />
        <% end %>
      <% end %>
    </svg>
    """
  end

  attr :id, :string, required: true
  attr :series, :map, required: true
  attr :label, :string, required: true

  defp bar_sparkline(assigns) do
    bars = assigns.series.bars
    count = max(length(bars), 1)
    max_val = bars |> Enum.map(&(&1.value || 0.0)) |> Enum.max(fn -> 0.0 end)
    scale = if max_val > 0, do: 48.0 / max_val, else: 0.0

    assigns = assign(assigns, bars: bars, count: count, scale: scale)

    ~H"""
    <svg
      id={@id}
      viewBox={"0 0 #{@count} 56"}
      preserveAspectRatio="none"
      class="block h-14 w-full"
      role="img"
      aria-label={@label}
    >
      <line
        x1="0"
        x2={@count}
        y1="54"
        y2="54"
        class="stroke-base-300"
        stroke-width="1"
        vector-effect="non-scaling-stroke"
      />
      <rect
        :for={{bar, i} <- Enum.with_index(@bars)}
        :if={(bar.value || 0.0) > 0}
        x={fmt(i + 0.15)}
        y={fmt(54.0 - bar.value * @scale)}
        width="0.7"
        height={fmt(bar.value * @scale)}
        class="fill-primary/70"
      />
    </svg>
    """
  end

  defp area_paths(coords, base) do
    points = Enum.map(coords, fn {x, y} -> "#{fmt(x)},#{fmt(y)}" end)
    {first_x, _} = hd(coords)
    {last_x, _} = List.last(coords)

    %{
      line: "M" <> Enum.join(points, "L"),
      area:
        "M#{fmt(first_x)},#{fmt(base)}L" <>
          Enum.join(points, "L") <> "L#{fmt(last_x)},#{fmt(base)}Z"
    }
  end

  defp summary_text(kind, %{state_class: :measurement, min: lo, max: hi}) do
    if Capability.format(kind, lo) == Capability.format(kind, hi) do
      Capability.format(kind, lo)
    else
      "#{Capability.format(kind, lo)} – #{Capability.format(kind, hi)}"
    end
  end

  defp summary_text(kind, %{total: total}) do
    gettext("Total %{value}", value: Capability.format(kind, total))
  end

  defp sparkline_label(kind, series, range) do
    period = if range == :day, do: gettext("24 hours"), else: gettext("7 days")

    gettext("%{name} over the last %{period}: %{range}",
      name: Capability.name(kind),
      period: period,
      range: summary_text(kind, series)
    )
  end

  defp bar_label(kind, series, range) do
    period = if range == :day, do: gettext("24 hours"), else: gettext("7 days")

    gettext("%{name} over the last %{period}: %{total}",
      name: Capability.name(kind),
      period: period,
      total: summary_text(kind, series)
    )
  end

  defp fmt(n), do: :erlang.float_to_binary(n / 1, decimals: 2)
end
