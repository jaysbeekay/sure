# What each income event came to per share, in the family currency, for the
# events whose share count is known.
#
# No provider's per-share figure is read. Only Trading212 stores one, gross of
# tax and without its currency.
#
# A payment is owed on the shares held at an ex-date, which nothing records.
# So the count is known only when the holdings show the same number on every
# day they cover from ENTITLEMENT_DAYS before the payment to the day before
# it: whichever day was the ex-date, the answer is the same. Otherwise the
# event has no figure rather than a guess.
class Portfolio::IncomePerShare
  ENTITLEMENT_DAYS = 60

  # Holdings from an account that syncs weekly need not have a row on the
  # window's first day. One this close to it still covers the window.
  COVERAGE_SLACK_DAYS = 7

  # `rows` are Portfolio::IncomeBySecurity rows, whose events come from
  # accounts already scoped to the family.
  def initialize(rows)
    @rows = rows
  end

  # { entry_id => BigDecimal }, without the events that have no figure.
  def to_h
    @to_h ||= begin
      payments = @rows.flat_map { |row| row.events.select { |event| event.amount.positive? }.map { |event| [ row.security.id, event ] } }
      shares = steady_shares(payments)

      payments.each_with_object({}) do |(_security_id, event), figures|
        figures[event.entry_id] = event.amount / shares[event.entry_id] if shares[event.entry_id]
      end
    end
  end

  private
    # { entry_id => shares }, in one query however many payments there are.
    # A position kept in two currencies has a row for each, so its count is
    # not known from either.
    def steady_shares(payments)
      return {} if payments.empty?

      sql = <<~SQL
        SELECT payments.entry_id, MIN(holdings.qty) AS shares
        FROM jsonb_to_recordset(CAST(:payments AS jsonb))
          AS payments(entry_id text, account_id uuid, security_id uuid, date date)
        JOIN holdings ON holdings.account_id = payments.account_id
          AND holdings.security_id = payments.security_id
          AND holdings.date BETWEEN payments.date - :entitlement_days AND payments.date - 1
        GROUP BY payments.entry_id, payments.date
        HAVING MIN(holdings.qty) = MAX(holdings.qty)
          AND MIN(holdings.qty) > 0
          AND COUNT(DISTINCT holdings.currency) = 1
          AND MIN(holdings.date) <= payments.date - :entitlement_days + :slack_days
      SQL
      binds = {
        payments: payments.map { |security_id, event| event.to_h.slice(:entry_id, :account_id, :date).merge(security_id: security_id) }.to_json,
        entitlement_days: ENTITLEMENT_DAYS,
        slack_days: COVERAGE_SLACK_DAYS
      }

      ActiveRecord::Base.connection.select_rows(ActiveRecord::Base.sanitize_sql_array([ sql, binds ]))
        .to_h { |entry_id, shares| [ entry_id, BigDecimal(shares.to_s) ] }
    end
end
