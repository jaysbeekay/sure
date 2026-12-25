# When each held security is next expected to pay, inferred from the dates it
# has paid on. Nothing here is announced by a company or a provider: a security
# whose payments follow no cadence has no entry.
#
# Each account is read on its own, since two brokers can credit one dividend
# more than a week apart. A cadence is a run of payments into it, each one step
# (a month, a quarter, half a year or a year) after the last, give or take its
# tolerance. A payment off the run is a special. A run may have one for every
# SPECIALS_PER payments on it, and no more than one among the latest
# SPECIALS_PER payments, so a payer that changed its cadence is not read by the
# old one. A payment since the run's last one that is nearer the expected date
# is the expected one, come early: nothing more is due from that run.
#
# A security then has one entry: the soonest date any account expects, and the
# last payments of the accounts that expect one within the tolerance of it.
class Portfolio::IncomeCalendar
  # Yearly and half-yearly dates follow the results announcement, which moves
  # by weeks. A yearly run needs three payments and not four because the fourth
  # would take more than three years to appear.
  Cadence = Data.define(:key, :months, :tolerance_days, :min_payments)
  CADENCES = [
    Cadence.new(key: :monthly, months: 1, tolerance_days: 7, min_payments: 4),
    Cadence.new(key: :quarterly, months: 3, tolerance_days: 14, min_payments: 4),
    Cadence.new(key: :half_yearly, months: 6, tolerance_days: 21, min_payments: 4),
    Cadence.new(key: :annual, months: 12, tolerance_days: 21, min_payments: 3)
  ].freeze

  SPECIALS_PER = 4

  # Tax withheld from a dividend is an entry of its own and can post a few days
  # after it. Entries this close are one payment.
  SAME_PAYMENT_DAYS = 5

  Payment = Data.define(:date, :amount, :events) do
    # Its entry, when that names the payment's per-share figure
    # (Portfolio::IncomePerShare): all of it paid on one day, no tax taken off.
    def entry_id
      events.first.entry_id if events.all? { |event| event.amount.positive? && event.date == date }
    end
  end

  Run = Data.define(:cadence, :payments, :drift) do
    def last = payments.first
    def next_date = last.date >> cadence.months
    def latest_date = next_date + cadence.tolerance_days
  end

  # `date` can be up to the cadence's tolerance before `as_of`: expected by
  # now and not on record yet. `amount` is what was last paid, not a forecast.
  Upcoming = Data.define(:security, :date, :amount, :entry_id, :cadence, :payments)

  # The first day of the history a yearly run needs: its payments, with the
  # last overdue by the whole tolerance and every step early by as much.
  def self.history_start(as_of)
    yearly = CADENCES.max_by(&:months)
    (as_of << yearly.months * yearly.min_payments) - yearly.tolerance_days * yearly.min_payments
  end

  # `rows` are Portfolio::IncomeBySecurity rows over the history, and
  # `positions` the [account id, security id] pairs held at `as_of`.
  def initialize(rows:, positions:, as_of:)
    @rows = rows
    @positions = positions.map { |pair| pair.map(&:to_s) }.to_set
    @as_of = as_of
  end

  # Soonest first, one entry a security.
  def upcoming
    @upcoming ||= @rows.filter_map { |row| upcoming_for(row) }
      .sort_by { |entry| [ entry.date, entry.security.ticker.to_s ] }
  end

  private
    # The per-share figure is before tax and the amount after it, so the entry is
    # named only when every payment in the amount could name its own.
    def upcoming_for(row)
      runs = row.events.group_by(&:account_id).filter_map do |account_id, events|
        run_of(payments_from(events)) if @positions.include?([ account_id.to_s, row.security.id.to_s ])
      end
      soonest = runs.min_by { |run| [ run.next_date, -run.payments.size ] }
      return nil if soonest.nil?

      due = runs.select { |run| run.next_date <= soonest.latest_date }.map(&:last)

      Upcoming.new(
        security: row.security, date: soonest.next_date, amount: due.sum(BigDecimal(0), &:amount),
        entry_id: (soonest.last.entry_id if due.all?(&:entry_id)), cadence: soonest.cadence.key, payments: soonest.payments.size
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

    # Drift settles a special paid within tolerance of the real payment.
    def run_of(payments)
      CADENCES.flat_map { |cadence| runs_on(cadence, payments) }
        .min_by { |run| [ -run.payments.size, run.drift ] }
    end

    # Runs that end at neighbouring payments share most of their steps, so each
    # payment's step back is looked up once.
    def runs_on(cadence, payments)
      previous = Hash.new do |found, payment|
        found[payment] = payment_near(payment.date << cadence.months, cadence, payments)
      end.compare_by_identity

      payments.filter_map { |last| run_ending(last, cadence, payments, previous) }
    end

    # The run that ends at `last`, newest first, or nil when there is none, or
    # when its next payment came early or is so late that the payer has stopped.
    def run_ending(last, cadence, payments, previous)
      on_run, drift = [ last ], 0
      while (payment = previous[on_run.last])
        drift += days_apart(payment.date, on_run.last.date << cadence.months)
        on_run << payment
      end

      run = Run.new(cadence: cadence, payments: on_run, drift: drift)
      run if run.latest_date >= @as_of && on_run.size >= cadence.min_payments && specials_allowed?(on_run, payments) && !paid_early?(run, payments)
    end

    # Payments up to the run's last one are always nearer to that.
    def paid_early?(run, payments)
      payments.any? { |payment| days_apart(payment.date, run.next_date) < days_apart(payment.date, run.last.date) }
    end

    def specials_allowed?(on_run, payments)
      specials = payments.select { |payment| payment.date >= on_run.last.date } - on_run

      specials.size * SPECIALS_PER <= on_run.size && (payments.last(SPECIALS_PER) & specials).size <= 1
    end

    # `payments` are in date order, and `date` is a step back from one of them,
    # so there is always one on or after it.
    def payment_near(date, cadence, payments)
      following = payments.bsearch_index { |payment| payment.date >= date }
      nearest = payments[[ following - 1, 0 ].max..following].min_by { |payment| days_apart(payment.date, date) }
      nearest if days_apart(nearest.date, date) <= cadence.tolerance_days
    end

    def days_apart(one, other)
      (one - other).to_i.abs
    end
end
