# Each security's income over one year against the year before it, from two
# Portfolio::Performance instances over adjoining windows.
#
# The amounts are always reported. The ratio is given only when it would say
# something about the income, and #status says why not otherwise:
#
# - :rate_missing  a payment in either year had no exchange rate and dropped
#   out, so the two sums may cover different payments. Withheld for every
#   security, as every ratio on the portfolio page is (R13).
# - :partial_year  nothing on record shows the security held when the previous
#   year began. Two payments against four is a purchase date, not a raise.
# - :no_base       the previous year paid nothing, or reversals took more than
#   it paid. Over zero the ratio is infinite and over a negative it changes
#   sign.
#
# LIMITATION: this compares what was received, not what was paid per share, so
# buying more of a security reads as a rise and selling some as a fall.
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
      return :partial_year unless recorded_by_start?(security)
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

    def recorded_by_start?(security)
      first = first_recorded_on[security.id.to_s]
      first.present? && first <= @previous.period.start_date
    end

    # { "security-uuid" => first date on record }. A holding or a trade, since
    # a linked account's holdings can start at the link while its trades go
    # back further. One query for each, whatever the number of securities.
    def first_recorded_on
      @first_recorded_on ||= begin
        held = Holding.where(account_id: @previous.account_ids, security_id: @security_ids)
          .where("qty > 0").group(:security_id).minimum(:date)
        traded = Entry.where(account_id: @previous.account_ids)
          .joins("JOIN trades ON trades.id = entries.entryable_id AND entries.entryable_type = 'Trade'")
          .where(trades: { security_id: @security_ids }).group("trades.security_id").minimum("entries.date")

        held.merge(traded) { |_id, first_held, first_traded| [ first_held, first_traded ].min }
      end
    end
end
