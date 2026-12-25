require "test_helper"

# What happens to the kind and category an import took from the Contribution
# label once that label is changed.
class Transaction::ContributionLabelTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @broker = accounts(:investment)
    @category = @family.investment_contributions_category
    @transaction = import(@broker).transaction
  end

  test "changing or clearing the label gives up the kind and category it set" do
    assert_equal [ "investment_contribution", @category ], [ @transaction.kind, @transaction.category ]

    [ "Other", "Dividend", "Sweep In", nil, "" ].each_with_index do |label, n|
      transaction = import(@broker, external_id: "deposit_#{n}").transaction
      transaction.update!(investment_activity_label: label)

      assert_equal "standard", transaction.reload.kind, "label #{label.inspect}"
      assert_nil transaction.category, "label #{label.inspect}"
    end
  end

  test "applies on a crypto account too, and not on a bank account" do
    crypto = import(accounts(:crypto)).transaction
    bank = accounts(:depository).entries.create!(
      name: "To broker", date: Date.current, amount: 100, currency: "USD",
      entryable: Transaction.new(kind: "investment_contribution", investment_activity_label: "Contribution")
    ).transaction

    [ crypto, bank ].each { |transaction| transaction.update!(investment_activity_label: "Other") }

    assert_equal "standard", crypto.reload.kind
    assert_equal "investment_contribution", bank.reload.kind
  end

  test "an edit that leaves the label alone keeps the kind and category" do
    @transaction.update!(merchant: merchants(:netflix))

    assert_equal [ "investment_contribution", @category ], [ @transaction.reload.kind, @transaction.category ]
  end

  test "a kind that did not come from the label stays" do
    unlabelled = record(kind: "investment_contribution", label: nil)
    relabelled_buy = record(kind: "investment_contribution", label: "Buy")
    one_time = record(kind: "one_time", label: "Contribution")

    [ unlabelled, relabelled_buy, one_time ].each { |transaction| transaction.update!(investment_activity_label: "Other") }

    assert_equal %w[investment_contribution investment_contribution one_time],
                 [ unlabelled, relabelled_buy, one_time ].map { |transaction| transaction.reload.kind }
  end

  test "a kind the user chose stays, whether locked earlier or set in the same save" do
    @transaction.lock_attr!(:kind)
    @transaction.update!(investment_activity_label: "Other")
    assert_equal [ "investment_contribution", @category ], [ @transaction.reload.kind, @transaction.category ]

    same_save = import(@broker, external_id: "same_save").transaction
    same_save.update!(investment_activity_label: "Other", kind: "one_time")
    assert_equal "one_time", same_save.reload.kind

    chosen = record(kind: "standard", label: "Contribution")
    chosen.update!(investment_activity_label: "Other", kind: "investment_contribution")
    assert_equal "investment_contribution", chosen.reload.kind
  end

  test "a kind set back to standard on its own leaves the category" do
    @transaction.update!(kind: "standard")

    assert_equal @category, @transaction.reload.category
  end

  test "a category the user locked or chose, or a rule set, stays" do
    locked = import(@broker, external_id: "locked").transaction
    locked.lock_attr!(:category_id)
    by_rule = import(@broker, external_id: "by_rule").transaction
    by_rule.update_columns(category_id: nil)
    by_rule.reload.enrich_attribute(:category_id, @category.id, source: "rule")
    other = import(@broker, external_id: "other").transaction
    other.update!(category: categories(:income))

    [ locked, by_rule, other ].each { |transaction| transaction.update!(investment_activity_label: "Other") }

    assert_equal %w[standard standard standard], [ locked, by_rule, other ].map { |transaction| transaction.reload.kind }
    assert_equal [ @category, @category, categories(:income) ], [ locked, by_rule, other ].map(&:category)
  end

  test "a row relabelled Transfer keeps its kind until it is relabelled again" do
    @transaction.update!(investment_activity_label: "Transfer")
    assert_equal [ "investment_contribution", @category ], [ @transaction.reload.kind, @transaction.category ]

    @transaction.update!(investment_activity_label: "Other")
    assert_equal [ "standard", nil ], [ @transaction.reload.kind, @transaction.category ]
  end

  # Loaded before the match was made, as a page or a rule run would have it.
  test "a leg of a pending or confirmed transfer keeps its kind" do
    @transaction.transfer
    match(Transaction.find(@transaction.id), status: "pending")
    @transaction.update!(investment_activity_label: "Other")
    assert_equal [ "investment_contribution", @category ], [ @transaction.reload.kind, @transaction.category ]

    outflow = record(kind: "investment_contribution", label: "Contribution", amount: 100)
    inflow = accounts(:depository).entries.create!(name: "In", date: Date.current, amount: -100, currency: "USD", entryable: Transaction.new)
    Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow.transaction, status: "confirmed")
    outflow.update!(investment_activity_label: "Other")
    assert_equal "investment_contribution", outflow.reload.kind
  end

  test "a part of a split transfer leg keeps its kind, and a part of any other row does not" do
    matched = import(@broker, external_id: "matched")
    match(matched.transaction, status: "pending")
    parts = [ matched, @transaction.entry ].map do |entry|
      entry.split!([ { name: "One", amount: -200 }, { name: "Two", amount: -300 } ]).first.transaction
    end

    parts.each { |part| part.update!(investment_activity_label: "Other") }

    assert_equal %w[investment_contribution standard], parts.map { |part| part.reload.kind }
  end

  # A rule leaves the entry open to the next sync, unlike a user's edit.
  test "the next sync does not put back the kind and category after a rule changed the label" do
    rule = @family.rules.build(resource_type: "transaction", effective_date: 1.day.ago.to_date)
    action = Rule::Action.new(rule: rule, action_type: "set_investment_activity_label", value: "Other")
    action.apply(Transaction.where(id: @transaction.id))
    assert_equal [ "Other", "standard", nil ], state(@transaction)
    assert_not @transaction.entry.reload.protected_from_sync?

    import(@broker)

    assert_equal [ "Other", "standard", nil ], state(@transaction)
  end

  test "the next sync still classifies a deposit whose label was left alone" do
    @transaction.update_columns(kind: "standard", category_id: nil)

    import(@broker)

    assert_equal [ "Contribution", "investment_contribution", @category ], state(@transaction)
  end

  # The booked version arrives under its own id and claims the pending entry,
  # past the check that protects an entry the user edited.
  test "a pending deposit the user relabelled keeps that when it books" do
    [ "Other", nil ].each_with_index do |label, n|
      amount = -700 - n
      pending = import(@broker, external_id: "pending_#{n}", amount: amount, extra: { "plaid" => { "pending" => true } })
      pending.transaction.update!(investment_activity_label: label)
      pending.lock_saved_attributes!
      pending.mark_user_modified!

      booked = import(@broker, external_id: "booked_#{n}", amount: amount, pending_transaction_id: "pending_#{n}")

      assert_equal pending.id, booked.id, "precondition: the booking claimed the pending entry"
      assert_equal [ label, "standard", nil ], state(pending.transaction)
    end
  end

  private
    def import(account, external_id: "deposit", amount: -500, **options)
      Account::ProviderImportAdapter.new(account).import_transaction(
        external_id: external_id, amount: amount, currency: "USD", date: Date.current, name: "Tax refund",
        source: "plaid", investment_activity_label: "Contribution", allow_heuristic_matching: false, **options
      )
    end

    def record(kind:, label:, amount: -50)
      @broker.entries.create!(
        name: "Row", date: Date.current, amount: amount, currency: "USD",
        entryable: Transaction.new(kind: kind, investment_activity_label: label)
      ).transaction
    end

    def match(transaction, status:)
      outflow = accounts(:depository).entries.create!(
        name: "To broker", date: Date.current, amount: 500, currency: "USD", entryable: Transaction.new
      )
      Transfer.create!(inflow_transaction: transaction, outflow_transaction: outflow.transaction, status: status)
    end

    def state(transaction)
      transaction.reload
      [ transaction.investment_activity_label, transaction.kind, transaction.category ]
    end
end
