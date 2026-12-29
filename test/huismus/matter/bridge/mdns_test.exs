defmodule Huismus.Matter.Bridge.MDNSTest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.Bridge.MDNS

  test "answers only exact matching subtypes and never poisons foreign fabrics or discriminators" do
    state = %{
      hostname: "huismus-bridge",
      addresses: [{192, 168, 1, 10}],
      services: %{
        "1111111111111111-0000000000000001" => %{
          service: "_matter._tcp.local",
          instance: "1111111111111111-0000000000000001",
          port: 5540,
          txt: ["SII=5000", "SAI=300", "T=1"],
          subtypes: ["_I1111111111111111._sub._matter._tcp.local"]
        },
        "ABCDEF0123456789" => %{
          service: "_matterc._udp.local",
          instance: "ABCDEF0123456789",
          port: 5540,
          txt: ["D=3840", "CM=1"],
          subtypes: [
            "_S15._sub._matterc._udp.local",
            "_L3840._sub._matterc._udp.local"
          ]
        }
      }
    }

    # Exact subtype matches are answered.
    assert [%{type: :ptr, data: "1111111111111111-0000000000000001._matter._tcp.local"} | _] =
             MDNS.match_question(state, %{
               type: :ptr,
               name: "_I1111111111111111._sub._matter._tcp.local"
             })

    assert [%{type: :ptr, data: "ABCDEF0123456789._matterc._udp.local"} | _] =
             MDNS.match_question(state, %{type: :ptr, name: "_S15._sub._matterc._udp.local"})

    # Foreign fabric and foreign discriminator queries MUST be ignored.
    assert MDNS.match_question(state, %{
             type: :ptr,
             name: "_I2222222222222222._sub._matter._tcp.local"
           }) == []

    assert MDNS.match_question(state, %{type: :ptr, name: "_S3._sub._matterc._udp.local"}) == []

    assert MDNS.match_question(state, %{type: :ptr, name: "_L1234._sub._matterc._udp.local"}) ==
             []
  end
end
