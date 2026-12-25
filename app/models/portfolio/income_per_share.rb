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
#
# What one security paid into one account on one day is added up first. A
# broker can book a dividend in parts, such as a payment in lieu for the
# shares it had lent out, and each part divided by every share would be too
# little. Each part then carries the day's figure, marked joint.
class Portfolio::IncomePerShare
  Figure = Data.define(:amount, :joint)

  ENTITLEMENT_DAYS = 60

  # Calculated holdings have a row for every day (Holding::Gapfillable). A
  # provider's own rows are written when it syncs, so the first and the last
  # of a window may be up to a week inside it.
  HOLDINGS_GAP_DAYS = 7

  # `rows` are Portfolio::IncomeBySecurity rows, whose events come from
  # accounts already scoped to the family. Rows of two overlapping periods can
  # be given together: an event in both is counted once.
  def initialize(rows)
    @rows = rows
  end

  # { entry_id => Figure }, without the events that have no figure.
  def to_h
    @to_h ||= days.each_with_index.with_object({}) do |((_key, events), index), figures|
      next unless steady_shares[index]

      figure = Figure.new(amount: events.sum(BigDecimal(0), &:amount) / steady_shares[index], joint: events.many?)
      events.each { |event| figures[event.entry_id] = figure }
    end
  end

  private
    # [[[account, security, date], events], ...], reversals and tax left out.
    def days
      @days ||= @rows
        .flat_map { |row| row.events.select { |event| event.amount.positive? }.map { |event| [ row.security.id, event ] } }
        .group_by { |security_id, event| [ event.account_id, security_id, event.date ] }
        .map { |key, payments| [ key, payments.map(&:last).uniq(&:entry_id) ] }
    end

    # { position in #days => shares }, in one query however many there are. A
    # position kept in two currencies has a row for each, so its count is not
    # known from either.
    def steady_shares
      @steady_shares ||= if days.empty?
        {}
      else
        sql = <<~SQL
          SELECT payments.index, MIN(holdings.qty) AS shares
          FROM jsonb_to_recordset(CAST(:payments AS jsonb))
            AS payments(index integer, account_id uuid, security_id uuid, date date)
          JOIN holdings ON holdings.account_id = payments.account_id
            AND holdings.security_id = payments.security_id
            AND holdings.date BETWEEN payments.date - :entitlement_days AND payments.date - 1
          GROUP BY payments.index, payments.date
          HAVING MIN(holdings.qty) = MAX(holdings.qty)
            AND MIN(holdings.qty) > 0
            AND COUNT(DISTINCT holdings.currency) = 1
            AND MIN(holdings.date) <= payments.date - :entitlement_days + :gap_days
            AND MAX(holdings.date) >= payments.date - 1 - :gap_days
        SQL
        payments = days.each_with_index.map { |((account_id, security_id, date), _events), index| { index: index, account_id: account_id, security_id: security_id, date: date } }
        binds = { payments: payments.to_json, entitlement_days: ENTITLEMENT_DAYS, gap_days: HOLDINGS_GAP_DAYS }

        ActiveRecord::Base.connection.select_rows(ActiveRecord::Base.sanitize_sql_array([ sql, binds ]))
          .to_h { |index, shares| [ index.to_i, BigDecimal(shares.to_s) ] }
      end
    end
end
