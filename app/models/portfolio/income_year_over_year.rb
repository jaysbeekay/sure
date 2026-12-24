# Each security's income over one year against the year before it, from two
# Portfolio::Performance instances over adjoining windows.
#
# The amounts are always reported. The ratio is given only when it would say
# something about the income, and #status says why not otherwise:
#
# - :rate_missing  a payment in either year had no exchange rate and dropped
#   out, so the two sums may cover different payments. Withheld for every
#   security, as every ratio on the portfolio page is (R13).
# - :partial_year  an account that paid in either year is not on record as
#   holding the security on the previous year's first day. Two payments
#   against four is a purchase date, not a raise.
# - :no_base       the previous year paid nothing, or reversals took more than
#   it paid. Over zero the ratio is infinite and over a negative it changes
#   sign.
#
# LIMITATION: this compares what was received, not what was paid per share, so
# buying more of a security reads as a rise and selling some as a fall. A
# payment that slips across the edge between the years moves with its date.
# For a linked account whose provider never reported a purchase, the holdings
# before the first trade it did report are worked back from today's position,
# and are taken as held.
class Portfolio::IncomeYearOverYear
  Change = Data.define(:current, :previous, :status) do
    # 0.1 == 10% more than the previous year; nil unless compared.
    def fraction
      (current - previous) / previous if status == :compared
    end
  end

  def initialize(current:, previous:, securities:)
    @current = current
    @previous = previous
    @security_ids = securities.map { |security| security.id.to_s }
  end

  def change_for(security)
    current, previous = [ @current, @previous ].map { |performance| income_of(performance).amount_for(security) }

    Change.new(current: current, previous: previous, status: status_for(security, previous))
  end

  private
    def status_for(security, previous)
      return :rate_missing if rate_missing?
      return :partial_year unless held_where_paid?(security)
      return :no_base unless previous.positive?

      :compared
    end

    def income_of(performance)
      @income ||= {}
      @income[performance] ||= Portfolio::IncomeBySecurity.from_income(performance.income)
    end

    def rate_missing?
      return @rate_missing if defined?(@rate_missing)

      @rate_missing = @current.rate_missing? || @previous.rate_missing?
    end

    def held_where_paid?(security)
      paying_accounts.fetch(security.id.to_s, []).all? { |account_id| opening_positions.include?([ account_id, security.id.to_s ]) }
    end

    # { "security-uuid" => accounts it paid into in either year }
    def paying_accounts
      @paying_accounts ||= [ @current, @previous ].flat_map { |performance| income_of(performance).rows }
        .select { |row| @security_ids.include?(row.security.id.to_s) }
        .group_by { |row| row.security.id.to_s }
        .transform_values { |rows| rows.flat_map { |row| row.events.map { |event| event.account_id.to_s } }.uniq }
    end

    # The [account, security] pairs held on the previous year's first day, in
    # one query. The latest holdings row of the week to that day decides, an
    # emptied position's row being one of nothing. Without a row, the trades
    # to that day do, since a linked account's holdings can start at the link.
    # A day can have a row in each of two currencies. The larger is read: no
    # quantity is negative, so it is above zero exactly when their sum is.
    def opening_positions
      @opening_positions ||= begin
        pairs = paying_accounts.flat_map { |security_id, account_ids| account_ids.map { |account_id| { account_id: account_id, security_id: security_id } } }
        pairs.empty? ? Set.new : ActiveRecord::Base.connection.select_rows(opening_positions_sql(pairs)).to_set
      end
    end

    def opening_positions_sql(pairs)
      ActiveRecord::Base.sanitize_sql_array([ <<~SQL, { pairs: pairs.to_json, opening: @previous.period.start_date, gap_days: Portfolio::IncomePerShare::HOLDINGS_GAP_DAYS } ])
        SELECT CAST(pairs.account_id AS text), CAST(pairs.security_id AS text)
        FROM jsonb_to_recordset(CAST(:pairs AS jsonb)) AS pairs(account_id uuid, security_id uuid)
        WHERE COALESCE(
          (SELECT holdings.qty FROM holdings
            WHERE holdings.account_id = pairs.account_id AND holdings.security_id = pairs.security_id
              AND holdings.date BETWEEN CAST(:opening AS date) - :gap_days AND :opening
            ORDER BY holdings.date DESC, holdings.qty DESC LIMIT 1),
          (SELECT SUM(trades.qty) FROM trades
            JOIN entries ON entries.entryable_id = trades.id AND entries.entryable_type = 'Trade'
            WHERE entries.account_id = pairs.account_id AND trades.security_id = pairs.security_id
              AND entries.date <= :opening)
        ) > 0
      SQL
    end
end
