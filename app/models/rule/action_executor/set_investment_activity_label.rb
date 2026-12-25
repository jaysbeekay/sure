class Rule::ActionExecutor::SetInvestmentActivityLabel < Rule::ActionExecutor
  def label
    "Set investment activity label"
  end

  def type
    "select"
  end

  def options
    Transaction::ACTIVITY_LABELS.map { |l| [ l, l ] }
  end

  def claimed_attributes
    [ :investment_activity_label ]
  end

  def actionable?(value)
    Transaction::ACTIVITY_LABELS.include?(value)
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil)
    return 0 unless Transaction::ACTIVITY_LABELS.include?(value)

    scope = transaction_scope

    unless ignore_attribute_locks
      scope = scope.enrichable(:investment_activity_label)
    end

    count_modified_resources(scope) do |txn|
      previous_label = txn.investment_activity_label
      modified = txn.enrich_attribute(
        :investment_activity_label,
        value,
        source: "rule",
        ignore_locks: ignore_attribute_locks
      )
      txn.follow_activity_label!(previous_label) if modified
      modified
    end
  end
end
