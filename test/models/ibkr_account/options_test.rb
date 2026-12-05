require "test_helper"

# A statement holding stock and listed options, run through the parser, the
# activity importer and a real materialization the way a sync runs them
# (test/fixtures/files/ibkr/flex_statement_options.xml).
#
# Listed options are activity only. Their fills are Trade entries with no
# quantity, so they move cash exactly once and are never replayed into a
# holding. A lifecycle leg (exercise, assignment, expiry) is the same shape at
# zero cash, beside the stock trade IBKR reports for the shares it delivers.
class IbkrAccount::OptionsTest < ActiveSupport::TestCase
  CALL_TICKER = "AAPL  260918C00200000".freeze
  PUT_TICKER = "AAPL  260515P00180000".freeze
  SHORT_CALL_TICKER = "AAPL  260918C00260000".freeze
  ASSIGNED_CALL_TICKER = "AAPL  260515C00190000".freeze

  OPTION_TICKERS = [ CALL_TICKER, PUT_TICKER, SHORT_CALL_TICKER, ASSIGNED_CALL_TICKER ].freeze

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(
      name: "IBKR Options",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.new(subtype: "brokerage")
    )
    @ibkr_account = @family.ibkr_items.create!(
      name: "IBKR",
      query_id: "QUERY123",
      token: "TOKEN123"
    ).ibkr_accounts.create!(
      name: "Main",
      ibkr_account_id: "U0000077",
      currency: "USD"
    )
    @ibkr_account.ensure_account_provider!(@account)

    @statement = IbkrItem::ReportParser.new(file_fixture("ibkr/flex_statement_options.xml").read).parse[:accounts].first
    @report_date = Date.new(2026, 6, 1)
  end

  test "the statement's NAV stays the account balance" do
    assert_equal BigDecimal("18000"), @statement[:current_balance]
    assert_equal BigDecimal("5000"), @statement[:cash_balance]

    process!

    @account.reload
    assert_equal BigDecimal("18000"), @account.balance
    assert_equal BigDecimal("5000"), @account.cash_balance
  end

  # An option security exists to name the contract on its trade activity. It
  # is offline, never priced, and has no holding -- neither a mark from IBKR
  # nor the premium paid is a position value here.
  test "an option is activity only: offline, unpriced and never held" do
    process!

    security = Security.find_by!(ticker: CALL_TICKER)
    assert security.offline?
    assert_equal "ibkr_option", security.offline_reason
    assert_nil security.price_provider
    assert_nil security.find_or_fetch_price(date: @report_date)
    assert_equal "AAPL 18SEP26 200 C", security.name

    assert_empty @account.holdings.where(security: security)
    assert_empty security.prices
  end

  test "health checks do not fetch quotes for an activity-only contract" do
    process!
    security = Security.find_by!(ticker: CALL_TICKER)
    security.expects(:price_data_provider).never

    Security::HealthChecker.new(security).run_check

    security.reload
    assert security.offline?
    assert_equal "ibkr_option", security.offline_reason
    assert_equal 0, security.failed_fetch_count
  end

  # The contract is its own security: resolving it under the underlying's
  # ticker would fold the premium into the stock's trade history.
  test "an option is its own security, not the underlying stock" do
    process!

    option = Security.find_by!(ticker: CALL_TICKER)
    stock = @account.entries.find_by!(external_id: "ibkr_trade_8004").entryable.security

    assert_equal "AAPL", stock.ticker
    assert_not_equal stock, option
  end

  test "a position and a trade of the same contract share one security, which is not held" do
    process!

    trade_security = @account.entries.find_by!(external_id: "ibkr_trade_8001").entryable.security
    position = @statement[:open_positions].find { |row| row["conid"] == "700001" }

    assert_equal CALL_TICKER, trade_security.ticker
    assert_equal position["symbol"], trade_security.ticker
    assert_empty @account.holdings.where(security: trade_security)
  end

  # The premium is cash, not a position: the Trade has no quantity, so the
  # codebase's existing qty-zero rule keeps it out of holdings and out of the
  # holdings price cache. The contract count and per-contract premium are
  # still on the activity, and the amount is what IBKR reports as cash.
  test "an option fill is a qty-zero Trade carrying the contract count, premium and cash" do
    process!

    entry = @account.entries.find_by!(external_id: "ibkr_trade_8001")
    trade = entry.entryable

    assert_equal CALL_TICKER, trade.security.ticker
    assert_equal BigDecimal("0"), trade.qty
    assert_equal BigDecimal("450"), trade.price, "4.50 a share x 100 shares a contract"
    assert_equal BigDecimal("1.80"), trade.fee
    assert_equal BigDecimal("1801.80"), entry.amount, "the 1,800 premium plus the commission"
    assert_equal "Buy", trade.investment_activity_label
    assert_equal "Buy 4.0 contracts of #{CALL_TICKER}", entry.name
  end

  test "a closing fill is a qty-zero Trade and nets its commission from cash" do
    process!

    entry = @account.entries.find_by!(external_id: "ibkr_trade_8002")
    trade = entry.entryable

    assert_equal BigDecimal("0"), trade.qty
    assert_equal BigDecimal("700"), trade.price
    assert_equal BigDecimal("0.45"), trade.fee
    assert_equal BigDecimal("-699.55"), entry.amount, "700 proceeds less the commission"
    assert_equal "Sell", trade.investment_activity_label
    assert_equal "Sell 1.0 contracts of #{CALL_TICKER}", entry.name
  end

  # Proceeds is the cash leg, so it decides: a premium printed at one price
  # but settled at another must move the cash IBKR actually reports.
  test "an option fill takes its cash from proceeds, not from price times quantity" do
    @statement[:trades].find { |row| row["trade_id"] == "8001" }["proceeds"] = "-1810.00"

    process!

    entry = @account.entries.find_by!(external_id: "ibkr_trade_8001")
    assert_equal BigDecimal("450"), entry.entryable.price
    assert_equal BigDecimal("1811.80"), entry.amount
  end

  # IBKR reports the option leg of an exercise at zero and the shares it
  # delivers as a stock trade at the strike. The option leg is a zero-cash
  # activity row, so the strike is counted once, on the stock leg.
  test "an exercise closes the contract as zero-cash activity and its stock leg carries the strike" do
    process!

    leg = @account.entries.find_by!(external_id: "ibkr_trade_8003")
    assert_equal BigDecimal("0"), leg.entryable.qty
    assert_equal BigDecimal("0"), leg.entryable.price
    assert_equal BigDecimal("0"), leg.amount
    assert_equal "Other", leg.entryable.investment_activity_label
    assert_equal "Exercise of 1 contract of #{CALL_TICKER}", leg.name

    stock = @account.entries.find_by!(external_id: "ibkr_trade_8004")
    assert_equal BigDecimal("100"), stock.entryable.qty
    assert_equal BigDecimal("200"), stock.entryable.price
    assert_equal BigDecimal("20001.00"), stock.amount, "20,000 strike cost plus the 1.00 commission"
  end

  test "an expiry closes the contract as zero-cash activity" do
    process!

    leg = @account.entries.find_by!(external_id: "ibkr_trade_8006")
    assert_equal BigDecimal("0"), leg.entryable.qty
    assert_equal BigDecimal("0"), leg.entryable.price
    assert_equal BigDecimal("0"), leg.amount
    assert_equal "Other", leg.entryable.investment_activity_label
    assert_equal "Expiration of 1 contract of #{PUT_TICKER}", leg.name
  end

  test "an assignment closes the contract as zero-cash activity and its stock leg carries the strike" do
    process!

    leg = @account.entries.find_by!(external_id: "ibkr_trade_8009")
    assert_equal BigDecimal("0"), leg.entryable.qty
    assert_equal BigDecimal("0"), leg.entryable.price
    assert_equal BigDecimal("0"), leg.amount
    assert_equal "Other", leg.entryable.investment_activity_label
    assert_equal "Assignment of 1 contract of #{ASSIGNED_CALL_TICKER}", leg.name

    stock = @account.entries.find_by!(external_id: "ibkr_trade_8010")
    assert_equal BigDecimal("-100"), stock.entryable.qty
    assert_equal BigDecimal("190"), stock.entryable.price
    assert_equal BigDecimal("-18998.80"), stock.amount, "-19,000 proceeds plus the 1.20 commission"
  end

  # A short option is activity, not a position. Its fill moves cash and has
  # no holding, so the short rows neither need a holding model nor make the
  # historical quantity reconstruction guess at one.
  test "a short option fill is imported as activity and never held" do
    process!

    entry = @account.entries.find_by!(external_id: "ibkr_trade_8007")
    trade = entry.entryable

    assert_equal SHORT_CALL_TICKER, trade.security.ticker
    assert_equal BigDecimal("0"), trade.qty
    assert_equal BigDecimal("300"), trade.price
    assert_equal BigDecimal("-299.45"), entry.amount, "300 proceeds less the commission"
    assert_equal "Sell", trade.investment_activity_label
    assert_empty @account.holdings.where(security: trade.security)
  end

  test "a replay updates the same entries instead of duplicating them" do
    process!

    entries = @account.entries.where(source: "ibkr").order(:external_id).pluck(:external_id, :amount)
    holdings = @account.holdings.order(:id).pluck(:external_id, :amount)

    process!

    assert_equal entries, @account.entries.where(source: "ibkr").order(:external_id).pluck(:external_id, :amount)
    assert_equal holdings, @account.holdings.order(:id).pluck(:external_id, :amount)
    assert_equal BigDecimal("18000"), @account.reload.balance
  end

  # Proceeds is the leg's cash, so it decides: a row IBKR reports with zero
  # proceeds moves no cash even if it carries a price (the strike, say). Using
  # the price would book the strike a second time, beside the stock leg.
  test "a lifecycle leg with zero proceeds is booked at zero even when it carries a price" do
    exercise = @statement[:trades].find { |row| row["trade_id"] == "8003" }
    exercise["trade_price"] = "200.00"

    process!

    leg = @account.entries.find_by!(external_id: "ibkr_trade_8003")
    assert_equal BigDecimal("0"), leg.entryable.price
    assert_equal BigDecimal("0"), leg.amount
  end

  # A lifecycle leg that names cash is a contract this import does not model
  # (a cash-settled one), or one IBKR priced some other way. Booking it at zero
  # would lose the cash, and booking its price would count the stock leg and
  # the option leg both. It is left out and reported; the stock leg still
  # carries the strike, and the balance is IBKR's NAV either way.
  test "a lifecycle leg that carries cash is reported, not booked at zero" do
    @statement[:trades].find { |row| row["trade_id"] == "8003" }["proceeds"] = "-11000.00"

    process!

    assert_nil @account.entries.find_by(external_id: "ibkr_trade_8003")

    stock = @account.entries.find_by!(external_id: "ibkr_trade_8004")
    assert_equal BigDecimal("20001.00"), stock.amount

    skipped = DebugLogEntry.find_by!(provider_key: "ibkr", message: "Skipped IBKR option rows that could not be imported safely")
    assert_equal({ "Exercise with cash" => 1 }, skipped.metadata["skipped_option_rows"])
  end

  # The contract's multiplier says what a contract is worth. Without one there
  # is no price that means anything, so the row is left out rather than counted
  # at a guessed 100 that mini and adjusted contracts do not follow.
  test "an option row without a multiplier is reported, not counted at a guessed 100" do
    @statement[:trades].find { |row| row["trade_id"] == "8001" }.delete("multiplier")
    @statement[:open_positions].find { |row| row["conid"] == "700001" }.delete("multiplier")

    process!

    assert_nil @account.entries.find_by(external_id: "ibkr_trade_8001")

    skipped = DebugLogEntry.find_by!(provider_key: "ibkr", message: "Skipped IBKR option rows that could not be imported safely")
    assert_equal({ "No multiplier" => 1 }, skipped.metadata["skipped_option_rows"])
  end

  # A zero-price row without a lifecycle code is still the row IBKR reported:
  # it closes the contract and moves no cash, so it is booked as that, without
  # a lifecycle name or label the statement does not support.
  test "a zero-price close without a lifecycle code is booked as a zero-cash trade" do
    @statement[:trades].find { |row| row["trade_id"] == "8003" }.delete("notes")

    process!

    entry = @account.entries.find_by!(external_id: "ibkr_trade_8003")
    assert_equal BigDecimal("0"), entry.amount
    assert_equal BigDecimal("0"), entry.entryable.qty
    assert_equal "Sell", entry.entryable.investment_activity_label
    assert_equal "Sell 1.0 contracts of #{CALL_TICKER}", entry.name
  end

  # The lifecycle codes documented by IBKR are the only ones treated as a
  # zero-cash resolution. Other notes/codes (a close's C, an open's O, and so
  # on) are ordinary trade markers and are booked from the row's proceeds, not
  # guessed into a cash leg.
  test "documented lifecycle codes are recognised exactly" do
    {
      "A" => :assignment,
      "AEx" => :exercise,
      "Ex" => :exercise,
      "MEx" => :exercise,
      "Ep" => :expiration,
      "GEA" => :expiration_or_assignment
    }.each do |code, action|
      row = @statement[:trades].find { |trade| trade["trade_id"] == "8003" }.with_indifferent_access
      row[:notes] = code

      processor = IbkrAccount::ActivitiesProcessor.new(@ibkr_account)
      assert_equal action, processor.send(:option_lifecycle_action, row)
    end
  end

  # The first PR takes listed equity options only. Futures options (FOP) need
  # contract semantics this import does not have, so they stay out and are
  # reported exactly as other unsupported categories are.
  test "futures options stay out of scope and are reported" do
    @statement[:trades] << @statement[:trades].find { |row| row["trade_id"] == "8001" }.merge(
      "trade_id" => "8011", "transaction_id" => "8011a", "asset_category" => "FOP",
      "conid" => "700011", "symbol" => "ES  260918C06000000", "description" => "ES 18SEP26 6000 C",
      "quantity" => "1", "multiplier" => "50", "trade_price" => "10.00", "proceeds" => "-500.00",
      "notes" => "O"
    )

    process!

    assert_nil @account.entries.find_by(external_id: "ibkr_trade_8011")
    assert_nil Security.find_by(ticker: "ES  260918C06000000")

    trades = DebugLogEntry.find_by!(provider_key: "ibkr", message: "Skipped IBKR trades of unsupported types")
    assert_equal({ "FOP" => 1 }, trades.metadata["skipped_trade_types"])
  end

  # The regression the Processor-only tests could not catch: the holding
  # materializer replays every non-zero-quantity trade, so a real import must
  # leave no option holding behind, must not let a premium become a price,
  # and must leave the equity holdings and the dated NAV as IBKR reports them.
  test "a full sync materializes no option holdings and keeps NAV, cash signs and equities" do
    process!

    Account::MarketDataImporter.any_instance.stubs(:import_all)
    sync = @account.syncs.create!
    Account::Syncer.new(@account).perform_sync(sync)

    @account.reload
    option_security_ids = Security.where(ticker: OPTION_TICKERS).ids
    assert_equal 4, option_security_ids.size

    assert_empty @account.holdings.where(security_id: option_security_ids)
    assert_equal 0, Security::Price.where(security_id: option_security_ids).count
    assert_equal 0, HoldingLot.where(security_id: option_security_ids).count

    assert_equal BigDecimal("18000"), @account.balance
    assert_equal BigDecimal("5000"), @account.cash_balance

    balance = @account.balances.find_by!(date: @report_date)
    assert_equal BigDecimal("18000"), balance.balance, "the dated NAV is still the balance"

    # The app derives a Balance row's cash as NAV minus stored holdings, so with
    # no option holding the option market value (1,000 here) sits in that cash
    # split. The row's total is IBKR's NAV, and account.cash_balance above is
    # the broker's CashReport ending cash; this patch does not invent a holding
    # to force the split.
    assert_equal BigDecimal("6000"), balance.cash_balance
    assert_equal BigDecimal("12000"), balance.balance - balance.cash_balance

    stock = @account.holdings.joins(:security).find_by!(securities: { ticker: "AAPL" }, date: @report_date)
    assert_equal BigDecimal("50"), stock.qty
    assert_equal BigDecimal("240"), stock.price
    assert_equal BigDecimal("12000"), stock.amount
    assert_equal 1, @account.holdings.where(date: @report_date).count

    option_entry_amounts = @account.entries
      .where(external_id: %w[ibkr_trade_8001 ibkr_trade_8002 ibkr_trade_8003 ibkr_trade_8005 ibkr_trade_8006 ibkr_trade_8007 ibkr_trade_8008 ibkr_trade_8009])
      .order(:external_id)
      .pluck(:external_id, :amount)
      .to_h

    assert_equal({
      "ibkr_trade_8001" => BigDecimal("1801.80"),
      "ibkr_trade_8002" => BigDecimal("-699.55"),
      "ibkr_trade_8003" => BigDecimal("0"),
      "ibkr_trade_8005" => BigDecimal("200.60"),
      "ibkr_trade_8006" => BigDecimal("0"),
      "ibkr_trade_8007" => BigDecimal("-299.45"),
      "ibkr_trade_8008" => BigDecimal("-249.50"),
      "ibkr_trade_8009" => BigDecimal("0")
    }, option_entry_amounts.transform_values { |amount| amount.to_d })

    @account.entries.trades.where(external_id: %w[ibkr_trade_8001 ibkr_trade_8002 ibkr_trade_8003 ibkr_trade_8005 ibkr_trade_8006 ibkr_trade_8007 ibkr_trade_8008 ibkr_trade_8009]).each do |entry|
      assert_equal BigDecimal("0"), entry.entryable.qty
    end

    stock_buy = @account.entries.find_by!(external_id: "ibkr_trade_8004")
    assert_equal BigDecimal("100"), stock_buy.entryable.qty
    assert_equal BigDecimal("20001.00"), stock_buy.amount

    stock_sell = @account.entries.find_by!(external_id: "ibkr_trade_8010")
    assert_equal BigDecimal("-100"), stock_sell.entryable.qty
    assert_equal BigDecimal("-18998.80"), stock_sell.amount
  end

  private

    def process!
      @ibkr_account.upsert_from_ibkr_statement!(@statement)
      IbkrAccount::Processor.new(@ibkr_account).process
    end
end
