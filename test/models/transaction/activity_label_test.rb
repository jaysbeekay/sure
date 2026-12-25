require "test_helper"

# How the kind and category an import takes from a Contribution label follow
# that label when a user or a rule takes it off or a user puts it back.
class Transaction::ActivityLabelTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @broker = accounts(:investment)
    @category = @family.investment_contributions_category
    @transaction = import(@broker).transaction
  end

  test "taking the Contribution label off, and putting it back, takes the kind and category with it" do
    assert_equal [ "Contribution", "investment_contribution", @category ], state(@transaction)

    [ [ "Other", "standard", nil ],
      [ "Contribution", "investment_contribution", @category ],
      [ nil, "standard", nil ],
      [ "Contribution", "investment_contribution", @category ],
      [ "Sweep In", "funds_movement", nil ],
      [ "Contribution", "investment_contribution", @category ],
      [ "Dividend", "standard", nil ] ].each do |expected|
      relabel(@transaction, expected.first)

      assert_equal expected, state(@transaction)
    end

    %w[Sweep\ Out Exchange].each_with_index do |label, n|
      transaction = import(@broker, external_id: "sweep_#{n}").transaction
      relabel(transaction, label)
      assert_equal [ label, "funds_movement", nil ], state(transaction)
    end
  end

  test "a contribution relabelled Transfer keeps its kind until it is relabelled again" do
    relabel(@transaction, "Transfer")
    assert_equal [ "Transfer", "investment_contribution", @category ], state(@transaction)

    relabel(@transaction, "Other")
    assert_equal [ "Other", "standard", nil ], state(@transaction)
  end

  test "no other label changes a kind" do
    sweep = import(@broker, external_id: "sweep", investment_activity_label: "Sweep In").transaction
    buy = import(@broker, external_id: "buy", investment_activity_label: "Buy").transaction

    relabel(sweep, "Dividend")
    relabel(buy, "Transfer")
    relabel(buy, "Exchange")

    assert_equal %w[funds_movement standard], [ sweep, buy ].map { |transaction| transaction.reload.kind }
  end

  test "a manual row keeps its kind and category whichever way its label changes" do
    manual = record(kind: "standard", label: "Other")
    relabel(manual, "Contribution")
    assert_equal [ "Contribution", "standard", nil ], state(manual)

    kept = record(kind: "investment_contribution", label: "Contribution")
    relabel(kept, "Other")
    assert_equal "investment_contribution", kept.reload.kind
  end

  test "applies on a crypto account too, and not on a bank account" do
    crypto = import(accounts(:crypto)).transaction
    bank = import(accounts(:depository)).transaction
    bank.update!(kind: "investment_contribution")

    [ crypto, bank ].each { |transaction| relabel(transaction, "Other") }
    assert_equal %w[standard investment_contribution], [ crypto, bank ].map { |transaction| transaction.reload.kind }

    bank.update!(kind: "standard")
    relabel(bank, "Contribution")
    assert_equal "standard", bank.reload.kind
  end

  test "a kind that did not come from the label stays" do
    bought = import(@broker, external_id: "bought", investment_activity_label: "Buy", kind: "investment_contribution").transaction
    one_time = import(@broker, external_id: "one_time").transaction
    one_time.update!(kind: "one_time")

    relabel(bought, "Other")
    relabel(one_time, "Other")
    relabel(one_time, "Contribution")

    assert_equal %w[investment_contribution one_time], [ bought, one_time ].map { |transaction| transaction.reload.kind }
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
    kept_blank = import(@broker, external_id: "kept_blank", investment_activity_label: "Other").transaction
    kept_blank.lock_attr!(:category_id)

    [ locked, by_rule, other ].each { |transaction| relabel(transaction, "Other") }
    relabel(kept_blank, "Contribution")

    assert_equal [ [ "standard", @category ], [ "standard", @category ], [ "standard", categories(:income) ], [ "investment_contribution", nil ] ],
                 [ locked, by_rule, other, kept_blank ].map { |transaction| state(transaction).drop(1) }
  end

  test "a row that becomes a contribution, or never was one, keeps the category it has" do
    becomes = import(@broker, external_id: "becomes", investment_activity_label: "Other").transaction
    becomes.update!(category: categories(:income))
    never = import(@broker, external_id: "never", investment_activity_label: "Buy").transaction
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

    outflow = import(@broker, external_id: "outflow", amount: 100).transaction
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
  end

  # Older syncs could overwrite a matched leg's kind.
  test "the next sync repairs a confirmed transfer leg's kind on a relabelled row, and not a pending one's" do
    apply_rule("Other")
    transfer = match(@transaction.reload, status: "pending")
    @transaction.update_columns(kind: "one_time")
    import(@broker)
    assert_equal "one_time", @transaction.reload.kind

    transfer.update_columns(status: "confirmed")
    import(@broker)
    assert_equal [ "Other", "funds_movement" ], state(@transaction).first(2)
  end

  test "a label a rule set to what the provider says leaves the row to the sync" do
    apply_rule("Other")
    apply_rule("Contribution")
    assert_equal [ "Contribution", "standard", nil ], state(@transaction)

    import(@broker)

    assert_equal [ "Contribution", "investment_contribution", @category ], state(@transaction)
  end

  # What a rule set on another field, or something else set on the label, is
  # not a label of the family's own.
  test "a provider correcting its own label still updates the kind" do
    @transaction.enrich_attribute(:merchant_id, merchants(:netflix).id, source: "rule")
    @transaction.send(:log_enrichment, attribute_name: "investment_activity_label", attribute_value: "Contribution", source: "plaid")
    import(@broker, investment_activity_label: "Transfer")
    assert_equal "funds_movement", @transaction.reload.kind

    other = import(@broker, external_id: "corrected", investment_activity_label: "Other").transaction
    import(@broker, external_id: "corrected")
    assert_equal [ "investment_contribution", @category ], state(other).drop(1)
  end

  # Rules run in the order of their actions, and the transfer action skips a
  # row whose kind already says transfer.
  test "a rule that sets a label and a transfer still makes the transfer, in either order" do
    %w[Transfer Contribution].each do |label|
      [ [ :label, :transfer ], [ :transfer, :label ] ].each do |order|
        row = import(@broker, external_id: "#{label}_#{order.first}", investment_activity_label: "Other").transaction
        order.each { |step| step == :label ? apply_rule(label, row) : make_transfer(row) }

        assert_equal [ label, "funds_movement" ], state(row).first(2)
        assert row.transfer&.confirmed?, "#{label}, #{order.first} first"
      end
    end
  end

  # As before, a synced contribution is skipped by the transfer action while
  # its kind stands. Labelled Other first, it no longer is.
  test "a synced contribution with a label and a transfer action" do
    apply_rule("Transfer")
    make_transfer(@transaction)
    assert_equal [ "Transfer", "investment_contribution" ], state(@transaction).first(2)
    assert_nil @transaction.transfer

    relabelled = import(@broker, external_id: "relabelled").transaction
    apply_rule("Other", relabelled)
    make_transfer(relabelled)
    assert relabelled.reload.transfer&.confirmed?

    transfer_first = import(@broker, external_id: "transfer_first").transaction
    make_transfer(transfer_first)
    apply_rule("Other", transfer_first)
    assert_equal [ "Other", "standard", nil ], state(transfer_first)
  end

  # Both changes land or neither does.
  test "a rule interrupted between the label and the kind changes nothing" do
    Transaction.any_instance.stubs(:follow_activity_label!).raises(ActiveRecord::Deadlocked)

    assert_raises(ActiveRecord::Deadlocked) { apply_rule("Other") }
    assert_equal [ "Contribution", "investment_contribution", @category ], state(@transaction)
  end

  test "a rule reads the row again before it changes the label, and passes over a deleted one" do
    executor = Rule::ActionExecutor::SetInvestmentActivityLabel.new(@family.rules.build(resource_type: "transaction"))
    deleted = import(@broker, external_id: "deleted")
    rows = Transaction.where(id: [ @transaction.id, deleted.transaction.id ]).load
    Transaction.find(@transaction.id).update!(investment_activity_label: "Buy")
    deleted.destroy!

    executor.execute(rows, value: "Sweep In", ignore_attribute_locks: true)

    assert_equal [ "Sweep In", "investment_contribution", @category ], state(@transaction), "it was Buy by then, not Contribution"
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

    def make_transfer(transaction)
      rule = @family.rules.build(resource_type: "transaction", effective_date: 1.day.ago.to_date)
      Rule::Action.new(rule: rule, action_type: "set_as_transfer_or_payment", value: accounts(:depository).id)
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
