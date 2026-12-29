defmodule Huismus.Matter.Certificate do
  @moduledoc """
  Matter operational certificates (Matter spec 6.5).

  Devices store and exchange a compact TLV form, but the signature covers the
  same certificate as X.509 DER. So both forms are built from one description
  and have to agree byte for byte; the tests hold them to the vectors of the
  Matter reference implementation.
  """

  import Bitwise

  require Logger

  alias MatterEx.Crypto.Certificate, as: Crypto
  alias MatterEx.TLV

  defstruct [
    :serial,
    :issuer,
    :subject,
    :not_before,
    :public_key,
    :subject_key_id,
    :authority_key_id,
    not_after: nil,
    ca: false,
    key_usage: [],
    ext_key_usage: []
  ]

  @matter_epoch ~U[2000-01-01 00:00:00Z]

  # Distinguished name attributes: TLV tag and last arc of the OID
  # 1.3.6.1.4.1.37244.1.x.
  @dn_attributes %{node_id: {17, 1}, icac_id: {19, 3}, rcac_id: {20, 4}, fabric_id: {21, 5}}
  @matter_dn_oid <<0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0xA2, 0x7C, 0x01>>

  @ecdsa_with_sha256 <<0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02>>
  @ec_public_key <<0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01>>
  @prime256v1 <<0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07>>
  @basic_constraints <<0x55, 0x1D, 0x13>>
  @key_usage <<0x55, 0x1D, 0x0F>>
  @ext_key_usage <<0x55, 0x1D, 0x25>>
  @subject_key_id <<0x55, 0x1D, 0x0E>>
  @authority_key_id <<0x55, 0x1D, 0x23>>

  # Bit positions as X.509 numbers them; Matter's TLV uses 1 <<< position.
  @key_usages [
    digital_signature: 0,
    non_repudiation: 1,
    key_encipherment: 2,
    data_encipherment: 3,
    key_agreement: 4,
    key_cert_sign: 5,
    crl_sign: 6
  ]
  @ext_key_usages [
    server_auth: {1, <<0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01>>},
    client_auth: {2, <<0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02>>}
  ]

  @doc "A key id as X.509 derives it: the SHA-1 of the public key."
  def key_id(public_key), do: :crypto.hash(:sha, public_key)

  @doc "A fresh serial number; positive, so its DER form needs no padding."
  def serial do
    <<first, rest::binary-7>> = :crypto.strong_rand_bytes(8)
    <<band(first, 0x7F), rest::binary>>
  end

  @doc """
  Signs `cert` with the issuer's private key. Returns the TLV form, which
  devices take, and the DER form.
  """
  def sign(%__MODULE__{} = cert, issuer_private_key) do
    tbs = tbs(cert)
    signature = Crypto.sign(tbs, issuer_private_key)
    algorithm = seq([oid(@ecdsa_with_sha256)])
    der = IO.iodata_to_binary(seq([tbs, algorithm, der(0x03, [0, signature])]))

    {to_tlv(cert, Crypto.der_signature_to_raw(signature)), der}
  end

  @doc """
  Reads a certificate in TLV form. Returns `{:ok, cert, raw_signature}`, or
  `{:error, :invalid_certificate}` for anything `to_tlv/2` would not write,
  such as attributes or extensions it does not know.
  """
  def from_tlv(tlv) do
    %{
      1 => serial,
      3 => issuer,
      4 => not_before,
      5 => not_after,
      6 => subject,
      9 => public_key,
      10 => extensions,
      11 => signature
    } = TLV.decode(tlv)

    [] = Map.keys(extensions) -- [1, 2, 3, 4, 5]

    cert = %__MODULE__{
      serial: serial,
      issuer: dn_from_tlv(issuer),
      subject: dn_from_tlv(subject),
      not_before: from_matter_time(not_before),
      not_after: from_matter_time(not_after),
      public_key: public_key,
      ca: get_in(extensions, [1, 1]) || false,
      key_usage: for({usage, bit} <- @key_usages, band(extensions[2], 1 <<< bit) != 0, do: usage),
      ext_key_usage: Enum.map(extensions[3] || [], &ext_key_usage_from_id!/1),
      subject_key_id: extensions[4],
      authority_key_id: extensions[5]
    }

    {:ok, cert, signature}
  rescue
    error ->
      Logger.warning("Matter certificate TLV decode failed: #{Exception.message(error)}")
      {:error, :invalid_certificate}
  end

  @doc """
  Checks that `tlv` is an operational certificate for `node_id` in fabric
  `fabric_id`, signed by the root with `root_public_key`. Devices in a
  fabric whose root signs node certificates directly carry no ICAC.
  """
  def verify_noc(tlv, root_public_key, fabric_id, node_id) do
    with {:ok, cert, signature} <- from_tlv(tlv) do
      cond do
        cert.ca or Enum.sort(cert.subject) != Enum.sort(node_id: node_id, fabric_id: fabric_id) ->
          {:error, :wrong_peer}

        not Crypto.verify_raw(tbs(cert), signature, root_public_key) ->
          {:error, :untrusted_certificate}

        true ->
          :ok
      end
    end
  end

  @doc "The DER TBSCertificate, which the signature covers."
  def tbs(%__MODULE__{} = cert) do
    seq([
      der(0xA0, integer(<<2>>)),
      integer(cert.serial),
      seq([oid(@ecdsa_with_sha256)]),
      name(cert.issuer),
      seq([time(cert.not_before), time(cert.not_after)]),
      name(cert.subject),
      seq([seq([oid(@ec_public_key), oid(@prime256v1)]), der(0x03, [0, cert.public_key])]),
      der(0xA3, seq(extensions(cert)))
    ])
    |> IO.iodata_to_binary()
  end

  @doc "The TLV form, with a raw (r || s) signature."
  def to_tlv(%__MODULE__{} = cert, raw_signature) do
    extensions =
      %{
        1 => {:struct, %{1 => {:bool, cert.ca}}},
        2 => {:uint, key_usage_flags(cert.key_usage)},
        4 => {:bytes, cert.subject_key_id},
        5 => {:bytes, cert.authority_key_id}
      }
      |> then(fn extensions ->
        case cert.ext_key_usage do
          [] ->
            extensions

          usages ->
            Map.put(extensions, 3, {:array, Enum.map(usages, &{:uint, ext_key_usage_id(&1)})})
        end
      end)

    TLV.encode(%{
      1 => {:bytes, cert.serial},
      2 => {:uint, 1},
      3 => {:list, dn_tlv(cert.issuer)},
      4 => {:uint32, matter_time(cert.not_before)},
      5 => {:uint32, matter_time(cert.not_after)},
      6 => {:list, dn_tlv(cert.subject)},
      7 => {:uint, 1},
      8 => {:uint, 1},
      9 => {:bytes, cert.public_key},
      10 => {:list, extensions},
      11 => {:bytes, raw_signature}
    })
  end

  # TLV lists are encoded in tag order, so DER uses that order too.
  defp sorted_dn(dn), do: Enum.sort_by(dn, fn {attribute, _} -> @dn_attributes[attribute] end)

  defp dn_tlv(dn) do
    Map.new(sorted_dn(dn), fn {attribute, value} ->
      {tag, _arc} = @dn_attributes[attribute]
      {tag, {:uint64, value}}
    end)
  end

  # Each attribute is its own RDN; ids are 16 uppercase hex digits.
  defp name(dn) do
    seq(
      for {attribute, value} <- sorted_dn(dn) do
        {_tag, arc} = @dn_attributes[attribute]
        hex = value |> Integer.to_string(16) |> String.pad_leading(16, "0")
        der(0x31, seq([oid(@matter_dn_oid <> <<arc>>), der(0x0C, hex)]))
      end
    )
  end

  defp dn_from_tlv(dn) do
    for {tag, value} <- dn do
      {attribute, _tag_and_arc} = Enum.find(@dn_attributes, fn {_, {t, _}} -> t == tag end)
      {attribute, value}
    end
  end

  defp from_matter_time(0), do: nil
  defp from_matter_time(seconds), do: DateTime.add(@matter_epoch, seconds)

  # 0 means "no well-defined expiration".
  defp matter_time(nil), do: 0
  defp matter_time(%DateTime{} = time), do: DateTime.diff(time, @matter_epoch)

  defp time(nil), do: der(0x18, "99991231235959Z")
  defp time(%DateTime{year: year} = t) when year < 2050, do: der(0x17, strftime(t, "%y"))
  defp time(%DateTime{} = t), do: der(0x18, strftime(t, "%Y"))

  defp strftime(time, year), do: Calendar.strftime(time, year <> "%m%d%H%M%SZ")

  defp extensions(cert) do
    basic_constraints = if cert.ca, do: seq([<<0x01, 0x01, 0xFF>>]), else: seq([])

    ext_key_usage =
      if cert.ext_key_usage != [] do
        oids = Enum.map(cert.ext_key_usage, fn usage -> oid(elem(@ext_key_usages[usage], 1)) end)
        [extension(@ext_key_usage, true, seq(oids))]
      else
        []
      end

    [
      extension(@basic_constraints, true, basic_constraints),
      extension(@key_usage, true, key_usage_bits(cert.key_usage))
    ] ++
      ext_key_usage ++
      [
        extension(@subject_key_id, false, der(0x04, cert.subject_key_id)),
        extension(@authority_key_id, false, seq([der(0x80, cert.authority_key_id)]))
      ]
  end

  defp extension(id, true, value), do: seq([oid(id), <<0x01, 0x01, 0xFF>>, der(0x04, value)])
  defp extension(id, false, value), do: seq([oid(id), der(0x04, value)])

  defp key_usage_flags(usages),
    do: Enum.reduce(usages, 0, fn usage, flags -> flags ||| 1 <<< @key_usages[usage] end)

  # A BIT STRING numbers bits from the most significant one and drops trailing zeros.
  defp key_usage_bits(usages) do
    last = usages |> Enum.map(&@key_usages[&1]) |> Enum.max()
    size = div(last, 8) + 1

    value =
      Enum.reduce(usages, 0, fn usage, value ->
        value ||| 1 <<< (size * 8 - 1 - @key_usages[usage])
      end)

    der(0x03, [7 - rem(last, 8), <<value::size(size * 8)>>])
  end

  defp ext_key_usage_id(usage), do: elem(@ext_key_usages[usage], 0)

  defp ext_key_usage_from_id!(id) do
    {usage, _id_and_oid} = Enum.find(@ext_key_usages, fn {_, {usage_id, _}} -> usage_id == id end)
    usage
  end

  defp seq(items), do: der(0x30, items)
  defp oid(id), do: der(0x06, id)

  defp integer(<<1::1, _::bitstring>> = bytes), do: der(0x02, [0, bytes])
  defp integer(bytes), do: der(0x02, bytes)

  defp der(tag, content) do
    content = IO.iodata_to_binary(content)
    [tag, der_length(byte_size(content)), content]
  end

  defp der_length(size) when size < 0x80, do: size
  defp der_length(size) when size < 0x100, do: [0x81, size]
  defp der_length(size), do: [0x82, <<size::16>>]
end
