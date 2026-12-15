defmodule Shatter.DHCP.OptionsTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [<<<: 2]

  alias Shatter.DHCP.Options

  @magic <<99, 130, 83, 99>>

  test "parse rejects missing magic cookie" do
    assert {:error, :invalid_magic_cookie} = Options.parse(<<1, 2, 3, 4, 255>>)
  end

  test "parse accepts bare end byte" do
    assert {:ok, []} = Options.parse(@magic <> <<255>>)
  end

  test "parse skips PAD bytes" do
    assert {:ok, [{53, 1}]} = Options.parse(@magic <> <<0, 0, 53, 1, 1, 255>>)
  end

  test "parse subnet mask (option 1)" do
    bin = @magic <> <<1, 4, 255, 255, 255, 0, 255>>
    assert {:ok, [{1, {255, 255, 255, 0}}]} = Options.parse(bin)
  end

  test "parse DHCP message type (option 53)" do
    bin = @magic <> <<53, 1, 3, 255>>
    assert {:ok, [{53, 3}]} = Options.parse(bin)
  end

  test "parse lease time (option 51)" do
    bin = @magic <> <<51, 4, 0, 1, 81, 128, 255>>
    assert {:ok, [{51, 86_400}]} = Options.parse(bin)
  end

  test "parse hostname (option 12)" do
    hostname = "myhost"
    bin = @magic <> <<12, byte_size(hostname)>> <> hostname <> <<255>>
    assert {:ok, [{12, "myhost"}]} = Options.parse(bin)
  end

  test "parse DNS servers (option 6, multiple)" do
    bin = @magic <> <<6, 8, 8, 8, 8, 8, 8, 8, 4, 4, 255>>
    assert {:ok, [{6, [{8, 8, 8, 8}, {8, 8, 4, 4}]}]} = Options.parse(bin)
  end

  test "parse router list (option 3)" do
    bin = @magic <> <<3, 4, 192, 168, 1, 1, 255>>
    assert {:ok, [{3, [{192, 168, 1, 1}]}]} = Options.parse(bin)
  end

  test "parse returns error for truncated options" do
    assert {:error, :truncated} = Options.parse(@magic <> <<53, 10>>)
  end

  test "parse returns error for IP list option with non-multiple-of-4 length" do
    bin = @magic <> <<3, 5, 192, 168, 1, 1, 0, 255>>
    assert {:error, :invalid_ip_list_length} = Options.parse(bin)
  end

  test "round-trip preserves all supported option types" do
    options = [
      {1, {255, 255, 255, 0}},
      {3, [{192, 168, 1, 1}]},
      {6, [{8, 8, 8, 8}, {8, 8, 4, 4}]},
      {12, "myhostname"},
      {50, {192, 168, 1, 50}},
      {51, 86_400},
      {53, 1},
      {54, {192, 168, 1, 1}},
      {55, [1, 3, 6, 15]},
      {61, <<1, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF>>}
    ]

    assert {:ok, ^options} = options |> Options.serialize() |> Options.parse()
  end

  describe "serialize/1 encodes everything parse/1 returns (#64)" do
    test "a known option with an unexpected length is kept raw and written back as-is" do
      bin = @magic <> <<51, 2, 0, 1, 53, 2, 1, 1, 1, 3, 255, 255, 0, 50, 0, 255>>

      assert {:ok, [{51, <<0, 1>>}, {53, <<1, 1>>}, {1, <<255, 255, 0>>}, {50, <<>>}] = parsed} =
               Options.parse(bin)

      assert Options.serialize(parsed) == bin
    end

    test "unknown options round-trip as raw binaries" do
      bin = @magic <> <<82, 6, 1, 4, 0, 0, 0, 1, 224, 0, 250, 3, 1, 2, 3, 255>>

      assert {:ok, [{82, <<1, 4, 0, 0, 0, 1>>}, {224, <<>>}, {250, <<1, 2, 3>>}]} =
               Options.parse(bin)

      assert bin |> Options.parse() |> elem(1) |> Options.serialize() == bin
    end

    test "empty IP lists and an empty parameter request list round-trip" do
      bin = @magic <> <<3, 0, 6, 0, 55, 0, 255>>
      assert {:ok, [{3, []}, {6, []}, {55, []}] = parsed} = Options.parse(bin)
      assert Options.serialize(parsed) == bin
    end

    test "renewal and rebinding times (58, 59) are 32-bit integers like the lease time" do
      options = [{51, 3600}, {58, 1800}, {59, 3150}]
      bin = Options.serialize(options)
      assert bin == @magic <> <<51, 4, 3600::32, 58, 4, 1800::32, 59, 4, 3150::32, 255>>
      assert {:ok, ^options} = Options.parse(bin)
    end

    test "random well-formed option sets round-trip byte for byte" do
      :rand.seed(:exsss, {64, 64, 64})

      for _ <- 1..500 do
        bin = @magic <> IO.iodata_to_binary(random_options()) <> <<255>>
        assert {:ok, parsed} = Options.parse(bin)
        assert Options.serialize(parsed) == bin
      end
    end

    test "PAD bytes and anything after End are dropped" do
      bin = @magic <> <<0, 53, 1, 1, 0, 0, 255, 0, 0>>

      assert bin |> Options.parse() |> elem(1) |> Options.serialize() ==
               @magic <> <<53, 1, 1, 255>>
    end

    test "a value with no encoding raises an ArgumentError naming the option" do
      for option <- [
            {58, :soon},
            {53, -1},
            {51, 1 <<< 32},
            {1, {1, 2, 3}},
            {3, [:a]},
            {200, 7},
            {256, "x"}
          ] do
        {code, _} = option
        error = assert_raise ArgumentError, fn -> Options.serialize([option]) end
        assert error.message =~ "option #{code}"
      end
    end

    test "a raw value longer than 255 bytes raises an ArgumentError" do
      error =
        assert_raise ArgumentError, fn -> Options.serialize([{82, :binary.copy(<<1>>, 256)}]) end

      assert error.message =~ "option 82"
    end
  end

  # Codes 1..254 (0 is PAD, 255 is End), each with a random-length value, so
  # known codes sometimes get the length they decode from and sometimes not.
  # The IP lists (3, 6) get a multiple of 4: parse/1 rejects anything else.
  defp random_options do
    for _ <- 0..:rand.uniform(8) do
      code = :rand.uniform(254)
      len = Enum.random([0, 1, 2, 4, 4, 4, 8, :rand.uniform(255)])
      len = if code in [3, 6], do: len - rem(len, 4), else: len
      [code, len, :rand.bytes(len)]
    end
  end
end
