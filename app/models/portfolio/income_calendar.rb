# When each held security is next expected to pay, inferred from the dates it
# has paid on. Nothing here is announced by a company or a provider: a security
# whose payments follow no cadence has no entry.
#
# A cadence is a run of payments, each one step (a month, a quarter or a year)
# after the last, give or take its tolerance. A payment off the run is a
# special: allowed once for every SPECIALS_PER payments on it, since a payer
# with more than that is on no cadence, or on another one.
class Portfolio::IncomeCalendar
  Cadence = Data.define(:key, :months, :tolerance_days, :min_payments)
  CADENCES = [
    Cadence.new(key: :monthly, months: 1, tolerance_days: 7, min_payments: 4),
    Cadence.new(key: :quarterly, months: 3, tolerance_days: 14, min_payments: 4),
    Cadence.new(key: :annual, months: 12, tolerance_days: 21, min_payments: 3)
  ].freeze

  SPECIALS_PER = 4

  # The history an annual run of three needs.
  HISTORY_YEARS = 3

  # One dividend reaches two accounts a few days apart, and tax withheld from
  # it is an entry of its own. Entries this close are one payment.
  SAME_PAYMENT_DAYS = 5

  Payment = Data.define(:date, :amount, :events)
  Run = Data.define(:cadence, :payments, :drift)
  # `date` can be up to the cadence's tolerance before `as_of`: expected by
  # now and not on record yet. `amount` is the last payment's, not a forecast,
  # and `entry_id` its entry, nil when it was made of several.
  Upcoming = Data.define(:security, :date, :amount, :entry_id, :cadence, :payments)

  # `rows` are Portfolio::IncomeBySecurity rows over the history.
  def initialize(rows:, held_security_ids:, as_of:)
    @rows = rows
    @held_security_ids = held_security_ids.map(&:to_s).to_set
    @as_of = as_of
  end

  # Soonest first, one entry a security.
  def upcoming
    @upcoming ||= @rows
      .select { |row| @held_security_ids.include?(row.security.id.to_s) }
      .filter_map { |row| upcoming_for(row) }
      .sort_by { |entry| [ entry.date, entry.security.ticker.to_s ] }
  end

  private
    def upcoming_for(row)
      payments = payments_from(row.events)
      runs = CADENCES.flat_map { |cadence| payments.filter_map { |last| run_ending(last, cadence, payments) } }
      # Drift settles a special paid within tolerance of the real payment.
      run = runs.min_by { |candidate| [ -candidate.payments.size, candidate.drift ] }
      return nil if run.nil?

      last = run.payments.first
      Upcoming.new(
        security: row.security, date: last.date >> run.cadence.months, amount: last.amount,
        entry_id: (last.events.first.entry_id if last.events.one?), cadence: run.cadence.key, payments: run.payments.size
      )
    end

    # A group that nets to nothing or less, a payment and its reversal, is not
    # a payment.
    def payments_from(events)
      events.sort_by(&:date)
        .chunk_while { |earlier, later| (later.date - earlier.date).to_i <= SAME_PAYMENT_DAYS }
        .map { |group| Payment.new(date: group.first.date, amount: group.sum(BigDecimal(0), &:amount), events: group) }
        .select { |payment| payment.amount.positive? }
    end

    # The run that ends at `last`, newest first, or nil when there is none, or
    # when its next payment is so late that the payer has stopped.
    def run_ending(last, cadence, payments)
      return nil if (last.date >> cadence.months) + cadence.tolerance_days < @as_of

      run, drift = [ last ], 0
      while (previous = payment_near(run.last.date << cadence.months, cadence, payments))
        drift += days_apart(previous.date, run.last.date << cadence.months)
        run << previous
      end

      specials = payments.count { |payment| payment.date >= run.last.date } - run.size
      return nil if run.size < cadence.min_payments || specials * SPECIALS_PER > run.size

      Run.new(cadence: cadence, payments: run, drift: drift)
    end

    def payment_near(date, cadence, payments)
      nearest = payments.min_by { |payment| days_apart(payment.date, date) }
      nearest if days_apart(nearest.date, date) <= cadence.tolerance_days
    end

    def days_apart(one, other)
      (one - other).to_i.abs
    end
end
