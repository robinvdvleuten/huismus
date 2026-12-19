defmodule Huismus.Matter.CertificateTest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.{Certificate, Fabric}

  # Test vectors from the Matter reference implementation, connectedhomeip
  # (src/credentials/tests/CHIPCert_test_vectors.cpp, Apache-2.0).
  @root_tlv Base.decode16!(
              String.replace(
                """
                15300108534C4582736235142402013703271401000000CACACACA182604EF171B2726056EB5B94C37062714
                01000000CACACACA18240701240801300941043B88460EC9687A5D0F3B4B3B13FCD299C2F6D5051D003EE49C
                9924CF98F4F780EB20FD37C8D358347F5F87D08C3213E540AF11BAB9137E49354F0C5B6343DE63370A350129
                0118240260300414CC1308AF82CFEE505EB23B57BFE86A311665535F300514CC1308AF82CFEE505EB23B57BF
                E86A311665535F18300B40F7F0092690494E46C8B1C5CBD1A5085E1E65D4360F98E96C4E8E495DC5E216D0BF
                A23D8F57470D89FDDAF03F0464B0AE8E1F956D6F67A31124385824689780A918
                """,
                ~r/\s/,
                ""
              )
            )

  @root_der Base.decode16!(
              String.replace(
                """
                3082019E30820143A0030201020208534C458273623514300A06082A8648CE3D04030230223120301E060A2B
                0601040182A27C01040C1043414341434143413030303030303031301E170D3230313031353134323334335A
                170D3430313031353134323334325A30223120301E060A2B0601040182A27C01040C10434143414341434130
                303030303030313059301306072A8648CE3D020106082A8648CE3D030107034200043B88460EC9687A5D0F3B
                4B3B13FCD299C2F6D5051D003EE49C9924CF98F4F780EB20FD37C8D358347F5F87D08C3213E540AF11BAB913
                7E49354F0C5B6343DE63A3633061300F0603551D130101FF040530030101FF300E0603551D0F0101FF040403
                020106301D0603551D0E04160414CC1308AF82CFEE505EB23B57BFE86A311665535F301F0603551D23041830
                168014CC1308AF82CFEE505EB23B57BFE86A311665535F300A06082A8648CE3D0403020349003046022100F7
                F0092690494E46C8B1C5CBD1A5085E1E65D4360F98E96C4E8E495DC5E216D0022100BFA23D8F57470D89FDDA
                F03F0464B0AE8E1F956D6F67A31124385824689780A9
                """,
                ~r/\s/,
                ""
              )
            )

  @node_tlv Base.decode16!(
              String.replace(
                """
                1530010818E969BA0E089E232402013703271303000000CACACACA182604EF171B2726056EB5B94C37062711
                01000100DEDEDEDE27151D0000000000B0FA1824070124080130094104BCF6580D2D71E14416651F7C311B5E
                FCF9AEC0A8C10AF80927844C240F51A8EB23FA0744138887AC1E73CB72A054B6A0DB0622AA807071016313B1
                596C8552CF370A3501280118240201360304020401183004146967C912F8A3E689556F899B65D76F53FA65C7
                B6300514440CC69231C4CB5B37942426F81BBE24B7EF345C18300B40CE6EF393CBBC94F80EE290CB3C3D3733
                35BAB95907734D99D384A62A373B8484E1D41A04C3140FAA19E8A2B99B0C61E33C27EA913973E45B5BC6E39C
                270DAC5318
                """,
                ~r/\s/,
                ""
              )
            )

  @node_der Base.decode16!(
              String.replace(
                """
                308201E130820186A003020102020818E969BA0E089E23300A06082A8648CE3D04030230223120301E060A2B
                0601040182A27C01030C1043414341434143413030303030303033301E170D3230313031353134323334335A
                170D3430313031353134323334325A30443120301E060A2B0601040182A27C01010C10444544454445444530
                303031303030313120301E060A2B0601040182A27C01050C1046414230303030303030303030303144305930
                1306072A8648CE3D020106082A8648CE3D03010703420004BCF6580D2D71E14416651F7C311B5EFCF9AEC0A8
                C10AF80927844C240F51A8EB23FA0744138887AC1E73CB72A054B6A0DB0622AA807071016313B1596C8552CF
                A38183308180300C0603551D130101FF04023000300E0603551D0F0101FF04040302078030200603551D2501
                01FF0416301406082B0601050507030206082B06010505070301301D0603551D0E041604146967C912F8A3E6
                89556F899B65D76F53FA65C7B6301F0603551D23041830168014440CC69231C4CB5B37942426F81BBE24B7EF
                345C300A06082A8648CE3D0403020349003046022100CE6EF393CBBC94F80EE290CB3C3D373335BAB9590773
                4D99D384A62A373B8484022100E1D41A04C3140FAA19E8A2B99B0C61E33C27EA913973E45B5BC6E39C270DAC
                53
                """,
                ~r/\s/,
                ""
              )
            )

  @root_public_key Base.decode16!(
                     String.replace(
                       """
                       043B88460EC9687A5D0F3B4B3B13FCD299C2F6D5051D003EE49C9924CF98F4F780EB20FD37C8D358347F5F87
                       D08C3213E540AF11BAB9137E49354F0C5B6343DE63
                       """,
                       ~r/\s/,
                       ""
                     )
                   )

  @node_public_key Base.decode16!(
                     String.replace(
                       """
                       04BCF6580D2D71E14416651F7C311B5EFCF9AEC0A8C10AF80927844C240F51A8EB23FA0744138887AC1E73CB
                       72A054B6A0DB0622AA807071016313B1596C8552CF
                       """,
                       ~r/\s/,
                       ""
                     )
                   )

  defp hex(string), do: string |> String.replace(~r/\s/, "") |> Base.decode16!()

  defp root_cert do
    %Certificate{
      serial: hex("534C458273623514"),
      issuer: [rcac_id: 0xCACACACA00000001],
      subject: [rcac_id: 0xCACACACA00000001],
      not_before: ~U[2020-10-15 14:23:43Z],
      not_after: ~U[2040-10-15 14:23:42Z],
      public_key: @root_public_key,
      ca: true,
      key_usage: [:key_cert_sign, :crl_sign],
      subject_key_id: hex("CC1308AF82CFEE505EB23B57BFE86A311665535F"),
      authority_key_id: hex("CC1308AF82CFEE505EB23B57BFE86A311665535F")
    }
  end

  defp node_cert do
    %Certificate{
      serial: hex("18E969BA0E089E23"),
      issuer: [icac_id: 0xCACACACA00000003],
      subject: [node_id: 0xDEDEDEDE00010001, fabric_id: 0xFAB000000000001D],
      not_before: ~U[2020-10-15 14:23:43Z],
      not_after: ~U[2040-10-15 14:23:42Z],
      public_key: @node_public_key,
      key_usage: [:digital_signature],
      ext_key_usage: [:client_auth, :server_auth],
      subject_key_id: hex("6967C912F8A3E689556F899B65D76F53FA65C7B6"),
      authority_key_id: hex("440CC69231C4CB5B37942426F81BBE24B7EF345C")
    }
  end

  # The TBSCertificate is the first element of the DER certificate.
  defp tbs(<<0x30, 0x82, _::16, 0x30, 0x82, size::16, _::binary>> = der),
    do: binary_part(der, 4, size + 4)

  # The raw signature closes the TLV form, right before the end of the struct.
  defp raw_signature(tlv), do: binary_part(tlv, byte_size(tlv) - 65, 64)

  test "builds the reference root certificate in both forms" do
    assert Certificate.tbs(root_cert()) == tbs(@root_der)
    assert Certificate.to_tlv(root_cert(), raw_signature(@root_tlv)) == @root_tlv
  end

  test "builds the reference node certificate in both forms" do
    assert Certificate.tbs(node_cert()) == tbs(@node_der)
    assert Certificate.to_tlv(node_cert(), raw_signature(@node_tlv)) == @node_tlv
  end

  test "signs a certificate that X.509 tools accept" do
    {public_key, private_key} = :crypto.generate_key(:ecdh, :prime256v1)

    cert = %{
      root_cert()
      | serial: Certificate.serial(),
        public_key: public_key,
        not_after: nil,
        subject_key_id: Certificate.key_id(public_key),
        authority_key_id: Certificate.key_id(public_key)
    }

    {tlv, der} = Certificate.sign(cert, private_key)

    assert :public_key.pkix_verify(der, {{:ECPoint, public_key}, {:namedCurve, :secp256r1}})
    assert %{9 => ^public_key} = MatterEx.TLV.decode(tlv)
  end

  test "reads the reference certificates back from their TLV form" do
    assert Certificate.from_tlv(@root_tlv) == {:ok, root_cert(), raw_signature(@root_tlv)}
    assert Certificate.from_tlv(@node_tlv) == {:ok, node_cert(), raw_signature(@node_tlv)}
    assert Certificate.from_tlv(<<1, 2, 3>>) == {:error, :invalid_certificate}
  end

  describe "verify_noc/4" do
    setup do
      fabric = Fabric.new()
      {public_key, _private_key} = :crypto.generate_key(:ecdh, :prime256v1)
      %{fabric: fabric, noc: Fabric.issue_noc(fabric, public_key, 42)}
    end

    test "accepts a certificate our root signed for the node", %{fabric: fabric, noc: noc} do
      assert Certificate.verify_noc(noc, fabric.root_public_key, fabric.fabric_id, 42) == :ok
    end

    test "refuses a certificate another root signed", %{fabric: fabric, noc: noc} do
      other = Fabric.new()

      assert Certificate.verify_noc(noc, other.root_public_key, fabric.fabric_id, 42) ==
               {:error, :untrusted_certificate}
    end

    test "refuses a certificate for another node or fabric", %{fabric: fabric, noc: noc} do
      root = fabric.root_public_key
      assert Certificate.verify_noc(noc, root, fabric.fabric_id, 43) == {:error, :wrong_peer}
      assert Certificate.verify_noc(noc, root, fabric.fabric_id + 1, 42) == {:error, :wrong_peer}
    end

    test "refuses the root certificate itself", %{fabric: fabric} do
      assert {:error, _reason} =
               Certificate.verify_noc(
                 fabric.root_cert,
                 fabric.root_public_key,
                 fabric.fabric_id,
                 42
               )
    end
  end
end
