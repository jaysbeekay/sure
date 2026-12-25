require "test_helper"

# How the kind and category an import takes from an activity label follow the
# label once a user or a rule changes it.
class Transaction::ActivityLabelTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @broker = accounts(:investment)
    @category = @family.investment_contributions_category
    @transaction = import(@broker).transaction
  end

  test "a changed label gives the kind and category an import would" do
    assert_equal [ "Contribution", "investment_contribution", @category ], state(@transaction)

    [ [ "Other", "standard", nil ],
      [ "Contribution", "investment_contribution", @category ],
      [ "Transfer", "funds_movement", nil ],
      [ "Contribution", "investment_contribution", @category ],
      [ nil, "standard", nil ],
      [ "Sweep In", "funds_movement", nil ],
      [ "Dividend", "standard", nil ] ].each do |expected|
      relabel(@transaction, expected.first)

      assert_equal expected, state(@transaction)
    end
  end

  test "applies on a crypto account too, and not on a bank account" do
    crypto = import(accounts(:crypto)).transaction
    bank = record(account: accounts(:depository), kind: "standard", label: "Contribution")

    [ crypto, bank ].each { |transaction| relabel(transaction, "Transfer") }

    assert_equal "funds_movement", crypto.reload.kind
    assert_equal "standard", bank.reload.kind
  end

  test "a kind that did not come from the label stays" do
    hinted = record(kind: "funds_movement", label: nil)
    bought = record(kind: "investment_contribution", label: "Buy")
    one_time = record(kind: "one_time", label: "Contribution")

    [ hinted, bought, one_time ].each { |transaction| relabel(transaction, "Other") }

    assert_equal %w[funds_movement investment_contribution one_time],
                 [ hinted, bought, one_time ].map { |transaction| transaction.reload.kind }
  end

  test "a kind the user locked stays" do
    @transaction.lock_attr!(:kind)

    relabel(@transaction, "Other")

    assert_equal [ "Other", "investment_contribution", @category ], state(@transaction)
  end

  # A rule run loads its rows up front and may reach this one much later.
  test "a rule holding an older copy does not overwrite a kind the user set meanwhile" do
    older_copy = Transaction.find(@transaction.id)
    @transaction.update!(kind: "one_time")

    relabel(older_copy, "Other")

    assert_equal "one_time", @transaction.reload.kind
  end

  test "a category the user locked or chose, or a rule set, stays" do
    locked = import(@broker, external_id: "locked").transaction
    locked.lock_attr!(:category_id)
    by_rule = import(@broker, external_id: "by_rule").transaction
    by_rule.update_columns(category_id: nil)
    by_rule.reload.enrich_attribute(:category_id, @category.id, source: "rule")
    other = import(@broker, external_id: "other").transaction
    other.update!(category: categories(:income))
    kept_blank = record(kind: "standard", label: "Other")
    kept_blank.lock_attr!(:category_id)

    [ locked, by_rule, other ].each { |transaction| relabel(transaction, "Other") }
    relabel(kept_blank, "Contribution")

    assert_equal [ [ "standard", @category ], [ "standard", @category ], [ "standard", categories(:income) ], [ "investment_contribution", nil ] ],
                 [ locked, by_rule, other, kept_blank ].map { |transaction| state(transaction).drop(1) }
  end

  test "a row that becomes a contribution, or never was one, keeps the category it has" do
    becomes = record(kind: "standard", label: "Other")
    becomes.update!(category: categories(:income))
    never = record(kind: "standard", label: "Buy")
    never.update!(category: @category)

    relabel(becomes, "Contribution")
    relabel(never, "Other")

    assert_equal [ "Contribution", "investment_contribution", categories(:income) ], state(becomes)
    assert_equal [ "Other", "standard", @category ], state(never)
  end

  test "a leg of a pending or confirmed transfer keeps its kind" do
    @transaction.transfer
    match(Transaction.find(@transaction.id), status: "pending")
    relabel(@transaction, "Other")
    assert_equal [ "Other", "investment_contribution", @category ], state(@transaction)

    outflow = record(kind: "investment_contribution", label: "Contribution", amount: 100)
    inflow = record(account: accounts(:depository), kind: "standard", label: nil, amount: -100)
    Transfer.create!(outflow_transaction: outflow, inflow_transaction: inflow, status: "confirmed")
    relabel(outflow, "Other")
    assert_equal "investment_contribution", outflow.reload.kind
  end

  test "a part of a split transfer leg keeps its kind, and a part of any other row does not" do
    matched = import(@broker, external_id: "matched")
    match(matched.transaction, status: "pending")
    parts = [ matched, @transaction.entry ].map do |entry|
      entry.split!([ { name: "One", amount: -200 }, { name: "Two", amount: -300 } ]).first.transaction
    end

    parts.each { |part| relabel(part, "Other") }

    assert_equal %w[investment_contribution standard], parts.map { |part| part.reload.kind }
  end

  test "a rule's label sets the kind, and is not logged as changed when it was already there" do
    assert_equal 1, apply_rule("Other")
    assert_equal [ "Other", "standard", nil ], state(@transaction)
    assert_not @transaction.locked?(:kind)

    assert_equal 0, apply_rule("Other")
  end

  # A rule leaves the entry open to the next sync, unlike a user's edit. The
  # hint is what Trade Republic sends with a deposit it labels Contribution.
  test "the next sync keeps what a rule's label gave, whatever the provider says" do
    apply_rule("Other")
    assert_not @transaction.entry.reload.protected_from_sync?
    import(@broker)
    assert_equal [ "Other", "standard", nil ], state(@transaction)
    import(@broker, kind: "funds_movement")
    assert_equal [ "Other", "standard", nil ], state(@transaction)

    transfer = import(@broker, external_id: "transfer", investment_activity_label: "Transfer").transaction
    assert_equal "funds_movement", transfer.kind
    apply_rule("Dividend", transfer)
    import(@broker, external_id: "transfer", investment_activity_label: "Transfer")
    assert_equal [ "Dividend", "standard", nil ], state(transfer)
  end

  test "the next sync still classifies a row whose label was left alone" do
    @transaction.update_columns(kind: "standard", category_id: nil)
    import(@broker, kind: "funds_movement")
    assert_equal [ "Contribution", "investment_contribution", @category ], state(@transaction)

    hinted = import(@broker, external_id: "hinted", investment_activity_label: "Buy", kind: "funds_movement").transaction
    assert_equal "funds_movement", hinted.kind

    # Trade Republic books a buy this way. Only a Contribution label brings the category.
    bought = import(@broker, external_id: "bought", investment_activity_label: "Buy", kind: "investment_contribution").transaction
    assert_equal [ "Buy", "investment_contribution", nil ], state(bought)
  end

  # The booked version arrives under its own id and claims the pending entry,
  # past the check that protects an entry the user edited.
  test "a pending deposit the user relabelled keeps that when it books" do
    [ "Other", nil ].each_with_index do |label, n|
      amount = -700 - n
      pending = import(@broker, external_id: "pending_#{n}", amount: amount, extra: { "plaid" => { "pending" => true } })
      relabel(pending.transaction, label)
      pending.transaction.lock_attr!(:investment_activity_label)
      pending.mark_user_modified!

      booked = import(@broker, external_id: "booked_#{n}", amount: amount, pending_transaction_id: "pending_#{n}")

      assert_equal pending.id, booked.id, "precondition: the booking claimed the pending entry"
      assert_equal [ label, "standard", nil ], state(pending.transaction)
    end
  end

  private
    def import(account, external_id: "deposit", amount: -500, investment_activity_label: "Contribution", **options)
      Account::ProviderImportAdapter.new(account).import_transaction(
        external_id: external_id, amount: amount, currency: "USD", date: Date.current, name: "Tax refund",
        source: "plaid", investment_activity_label: investment_activity_label, allow_heuristic_matching: false, **options
      )
    end

    def record(kind:, label:, amount: -50, account: @broker)
      account.entries.create!(
        name: "Row", date: Date.current, amount: amount, currency: "USD",
        entryable: Transaction.new(kind: kind, investment_activity_label: label)
      ).transaction
    end

    def relabel(transaction, label)
      previous = transaction.investment_activity_label
      transaction.update!(investment_activity_label: label)
      transaction.follow_activity_label!(previous)
    end

    def apply_rule(label, transaction = @transaction)
      rule = @family.rules.build(resource_type: "transaction", effective_date: 1.day.ago.to_date)
      Rule::Action.new(rule: rule, action_type: "set_investment_activity_label", value: label)
                  .apply(Transaction.where(id: transaction.id))
    end

    def match(transaction, status:)
      outflow = record(account: accounts(:depository), kind: "standard", label: nil, amount: 500)
      Transfer.create!(inflow_transaction: transaction, outflow_transaction: outflow, status: status)
    end

    def state(transaction)
      transaction.reload
      [ transaction.investment_activity_label, transaction.kind, transaction.category ]
    end
end
