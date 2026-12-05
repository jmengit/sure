# frozen_string_literal: true

require "test_helper"

class IbkrAccount::DataHelpersTest < ActiveSupport::TestCase
  class TestHelper
    include IbkrAccount::DataHelpers

    public :parse_decimal
  end

  class OptionHelper
    include IbkrAccount::DataHelpers

    public :option?, :option_multiplier, :option_ticker, :price_scale
  end

  setup do
    @helper = TestHelper.new
    @options = OptionHelper.new
  end

  test "parse_decimal returns nil for nil input" do
    assert_nil @helper.parse_decimal(nil)
  end

  test "parse_decimal returns nil for blank string" do
    assert_nil @helper.parse_decimal("")
    assert_nil @helper.parse_decimal("   ")
  end

  test "parse_decimal returns nil for dash placeholder" do
    assert_nil @helper.parse_decimal("-")
  end

  test "parse_decimal converts parentheses notation to negative" do
    assert_equal BigDecimal("-1234.56"), @helper.parse_decimal("(1234.56)")
  end

  test "parse_decimal converts parentheses notation with comma-separated number" do
    assert_equal BigDecimal("-1234.56"), @helper.parse_decimal("(1,234.56)")
  end

  test "parse_decimal strips commas from positive numbers" do
    assert_equal BigDecimal("1234.56"), @helper.parse_decimal("1,234.56")
  end

  test "parse_decimal parses plain decimal string" do
    assert_equal BigDecimal("3351.00"), @helper.parse_decimal("3351.00")
  end

  test "parse_decimal returns nil for empty parentheses" do
    assert_nil @helper.parse_decimal("()")
  end

  test "parse_decimal returns nil for unclosed parenthesis" do
    assert_nil @helper.parse_decimal("(123")
  end

  test "parse_decimal returns nil for non-numeric string" do
    assert_nil @helper.parse_decimal("N/A")
    assert_nil @helper.parse_decimal("not_a_number")
  end

  test "option? is true only for the OPT asset category" do
    assert @options.option?({ "asset_category" => "OPT" })
    assert @options.option?({ "asset_category" => " opt " })
    assert_not @options.option?({ "asset_category" => "FOP" })
    assert_not @options.option?({ "asset_category" => "STK" })
  end

  test "option_multiplier reads the contract's multiplier, nil when it has no usable one" do
    assert_equal BigDecimal("100"), @options.option_multiplier("asset_category" => "OPT", "multiplier" => "100")
    assert_equal BigDecimal("10"), @options.option_multiplier("asset_category" => "OPT", "multiplier" => "10")

    assert_nil @options.option_multiplier("asset_category" => "OPT")
    assert_nil @options.option_multiplier("asset_category" => "OPT", "multiplier" => "0")
    assert_nil @options.option_multiplier("asset_category" => "OPT", "multiplier" => "N/A")
    assert_nil @options.option_multiplier("asset_category" => "STK", "multiplier" => "100")
  end

  test "an option's price is carried from its quoted premium to one contract" do
    row = { "asset_category" => "OPT", "multiplier" => "100" }

    assert_equal BigDecimal("100"), @options.price_scale(row)
    assert_equal BigDecimal("1"), @options.price_scale("asset_category" => "OPT")
    assert_equal BigDecimal("1"), @options.price_scale("asset_category" => "STK", "multiplier" => "100")
  end

  test "option_ticker is the OCC contract symbol, nil when the row has none" do
    assert_equal "AAPL  260918C00200000",
      @options.option_ticker("asset_category" => "OPT", "symbol" => " aapl  260918c00200000 ")
    assert_nil @options.option_ticker("asset_category" => "OPT", "symbol" => "")
  end
end
