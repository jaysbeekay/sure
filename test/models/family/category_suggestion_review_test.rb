require "test_helper"

class Family::CategorySuggestionReviewTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @family.accounts.each { |a| a.entries.delete_all }
    @account = accounts(:depository)
    @category = categories(:food_and_drink)
    @other_category = categories(:income)
    @review = Family::CategorySuggestionReview.new(@family, user: @user)
    use_ai_routes
  end

  # backlog

  test "backlog counts only uncategorised, unlocked transactions on accounts the user can annotate" do
    base = @review.backlog_count

    create_transaction(account: @account, name: "Open")
    assert_equal base + 1, @review.backlog_count, "an uncategorised transaction is counted"

    create_transaction(account: @account, name: "Categorised", category: @category)
    assert_equal base + 1, @review.backlog_count, "a categorised transaction is not"

    create_transaction(account: @account, name: "Locked").transaction.lock_attr!(:category_id)
    assert_equal base + 1, @review.backlog_count, "a transaction whose category is locked cannot be suggested for, so is not counted"

    create_transaction(account: @account, name: "Excluded", excluded: true)
    assert_equal base + 1, @review.backlog_count, "an excluded entry is not"

    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    create_transaction(account: foreign_account, name: "Foreign")
    assert_equal base + 1, @review.backlog_count, "another family's transaction is not"
  end

  test "backlog leaves out an account the user can only read" do
    member = users(:family_member)
    review = Family::CategorySuggestionReview.new(@family, user: member)
    accounts(:credit_card).entries.delete_all
    base = review.backlog_count

    create_transaction(account: accounts(:credit_card), name: "On a read-only share")
    assert_equal base, review.backlog_count

    create_transaction(account: accounts(:depository), name: "On a full-control share")
    assert_equal base + 1, review.backlog_count
  end

  # suggest

  test "suggest starts the person's request, and reuses it while it is pending" do
    create_transaction(account: @account, name: "Coffee")

    first = @review.suggest
    assert first.pending?
    assert_equal @user, first.user
    assert_equal first, @review.suggest
  end

  test "suggest with an empty backlog starts nothing" do
    assert_nil @review.suggest
    assert_equal 0, Family::CategorySuggestionRequest.count
  end

  test "the next batch is the 25 newest of 26" do
    backlog = create_backlog(26)

    assert_equal backlog.first(25).map(&:id).sort, @review.next_batch_transaction_ids.sort
  end

  test "batch shows only stored pairs still in the backlog" do
    open_txn, categorised, unknown_category = create_backlog(3)
    categorised.update!(category: @other_category)
    request = Family::CategorySuggestionRequest.create!(
      family: @family, user: @user, status: :complete,
      pairs: [ [ open_txn.id, @category.id ], [ categorised.id, @category.id ], [ unknown_category.id, SecureRandom.uuid ] ]
    )

    assert_equal [ [ open_txn, @category ] ], @review.batch(request).pairs
  end

  # A run can leave some of its batch unasked (a slice no model could fit), so what is left
  # is counted from the transactions the request asked about, not from the cap.
  test "batch counts as remaining every backlog transaction the request did not ask about" do
    backlog = create_backlog(30)
    asked = backlog.first(20)
    request = Family::CategorySuggestionRequest.create!(
      family: @family, user: @user, status: :complete, pairs: [], asked_transaction_ids: asked.map(&:id)
    )
    asked.first.update!(category: @other_category)

    assert_equal 10, @review.batch(request).remaining, "29 in the backlog, 19 of them asked about"
  end

  # accept

  # Provenance: a row is applied only with the token `suggest` signed for that exact pair,
  # so an edited or replayed form cannot record another category as the AI's answer.
  test "accept skips a row posted without the token the suggestion was signed with" do
    txn = create_transaction(account: @account, name: "Unsigned").transaction

    result = @review.accept([ { transaction_id: txn.id, category_id: @category.id } ])

    assert_equal 0, result.applied
    assert_equal 1, result.skipped
    assert_nil txn.reload.category_id
  end

  test "accept skips a row whose category was changed after the suggestion was signed" do
    txn = create_transaction(account: @account, name: "Edited").transaction
    row = signed(txn, @category).merge(category_id: @other_category.id)

    result = @review.accept([ row ])

    assert_equal 0, result.applied
    assert_nil txn.reload.category_id
  end

  test "accept skips a token signed for another transaction" do
    one = create_transaction(account: @account, name: "One").transaction
    two = create_transaction(account: @account, name: "Two").transaction
    row = { transaction_id: two.id, category_id: @category.id, token: @review.token_for(one.id, @category.id) }

    assert_equal 0, @review.accept([ row ]).applied
    assert_nil two.reload.category_id
  end

  test "accept skips a token signed for another user" do
    txn = create_transaction(account: @account, name: "Other user").transaction
    other = Family::CategorySuggestionReview.new(@family, user: users(:family_member))

    result = @review.accept([ signed(txn, @category, review: other) ])

    assert_equal 0, result.applied
  end

  test "accept skips a token that has expired" do
    txn = create_transaction(account: @account, name: "Old").transaction
    row = signed(txn, @category)

    travel(Family::CategorySuggestionReview::TOKEN_LIFETIME + 1.minute) do
      assert_equal 0, @review.accept([ row ]).applied
    end
    assert_equal 1, @review.accept([ row ]).applied
  end

  test "an exception on one row skips that row, logs it, and the others still apply" do
    bad = create_transaction(account: @account, name: "Bad").transaction
    good = create_transaction(account: @account, name: "Good").transaction
    Transaction.any_instance.stubs(:enrich_attribute).with { |*| true }.raises(ActiveRecord::StatementInvalid.new("boom")).then.returns(true)

    assert_difference "DebugLogEntry.where(category: 'category_suggestions', level: 'error').count", 1 do
      result = @review.accept([ signed(bad, @category), signed(good, @category) ])

      assert_equal 1, result.applied
      assert_equal 1, result.skipped
    end
  end

  test "accept applies only the posted rows" do
    posted = create_transaction(account: @account, name: "Posted").transaction
    left_alone = create_transaction(account: @account, name: "Left alone").transaction

    result = @review.accept([ signed(posted, @category) ])

    assert_equal 1, result.applied
    assert_equal @category.id, posted.reload.category_id
    assert_nil left_alone.reload.category_id
  end

  test "accept enriches as ai, locks the category and records the value the cache check compares" do
    txn = create_transaction(account: @account, name: "Posted").transaction

    assert_difference "DataEnrichment.where(source: 'ai', attribute_name: 'category_id').count", 1 do
      @review.accept([ signed(txn, @category) ])
    end

    txn.reload
    assert txn.locked?(:category_id)
    assert_equal @category.id, txn.data_enrichments.find_by!(attribute_name: "category_id", source: "ai").value
  end

  test "accept skips a row categorised since the suggestion, and does not overwrite it" do
    meanwhile = create_transaction(account: @account, name: "Categorised meanwhile").transaction
    still_open = create_transaction(account: @account, name: "Still open").transaction
    meanwhile.update!(category: @other_category)

    result = @review.accept([
      signed(meanwhile, @category),
      signed(still_open, @category)
    ])

    assert_equal 1, result.applied
    assert_equal 1, result.skipped
    assert_equal @other_category.id, meanwhile.reload.category_id
    assert_not meanwhile.locked?(:category_id)
    assert_equal @category.id, still_open.reload.category_id
  end

  # The race the row lock closes: the eligibility query ran, then someone
  # categorised the row before the write. Simulated by making the query stale.
  test "accept re-checks under the row lock when the eligibility query was stale" do
    txn = create_transaction(account: @account, name: "Raced").transaction
    txn.update!(category: @other_category)
    @review.stubs(:backlog_transaction_ids_among).returns([ txn.id ])

    result = @review.accept([ signed(txn, @category) ])

    assert_equal 0, result.applied
    assert_equal 1, result.skipped
    assert_equal @other_category.id, txn.reload.category_id
    assert_not txn.locked?(:category_id)
  end

  test "accept skips a row whose category was locked since the suggestion" do
    txn = create_transaction(account: @account, name: "Locked meanwhile").transaction
    txn.lock_attr!(:category_id)

    result = @review.accept([ signed(txn, @category) ])

    assert_equal 0, result.applied
    assert_equal 1, result.skipped
    assert_nil txn.reload.category_id
  end

  test "accept rejects a transaction from another family" do
    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: foreign_account, name: "Foreign").transaction

    assert_no_difference "DataEnrichment.count" do
      result = @review.accept([ signed(foreign, @category) ])
      assert_equal 0, result.applied
      assert_equal 1, result.skipped
    end
    assert_nil foreign.reload.category_id
  end

  test "accept rejects a category from another family" do
    txn = create_transaction(account: @account, name: "Posted").transaction
    foreign_category = families(:empty).categories.create!(name: "Foreign category", color: "#123456", lucide_icon: "shapes")

    result = @review.accept([ signed(txn, foreign_category) ])

    assert_equal 0, result.applied
    assert_equal 1, result.skipped
    assert_nil txn.reload.category_id
  end

  test "accept on an account the user can only read applies nothing" do
    review = Family::CategorySuggestionReview.new(@family, user: users(:family_member))
    txn = create_transaction(account: accounts(:credit_card), name: "Read-only share").transaction

    result = review.accept([ signed(txn, @category) ])

    assert_equal 0, result.applied
    assert_nil txn.reload.category_id
  end

  test "accept ignores malformed rows and duplicates without raising" do
    txn = create_transaction(account: @account, name: "Posted").transaction

    result = @review.accept([
      signed(txn, @category),
      signed(txn, @category),
      signed("not-a-uuid", @category),
      { transaction_id: nil, category_id: nil }
    ])

    assert_equal 1, result.applied
    assert_equal @category.id, txn.reload.category_id
  end

  # Active Record casts a malformed uuid to nil before the query reaches Postgres, so
  # neither id can raise; pinned for both columns, alone and beside a valid row.
  test "accept treats a malformed transaction or category id as a skipped row, not an error" do
    txn = create_transaction(account: @account, name: "Valid").transaction
    other = create_transaction(account: @account, name: "Other").transaction

    result = nil
    assert_nothing_raised do
      result = @review.accept([
        signed(txn, "not-a-uuid"),
        signed("also-bad", @category),
        signed(other, @category)
      ])
    end

    assert_equal 1, result.applied
    assert_equal 2, result.skipped
    assert_nil txn.reload.category_id
    assert_equal @category.id, other.reload.category_id
  end

  test "accept applied count equals the rows that were actually changed" do
    txns = Array.new(3) { |i| create_transaction(account: @account, name: "Row #{i}").transaction }
    before = Transaction.where(id: txns.map(&:id)).where.not(category_id: nil).count

    result = @review.accept(txns.map { |t| signed(t, @category) })

    after = Transaction.where(id: txns.map(&:id)).where.not(category_id: nil).count
    assert_equal 3, result.applied
    assert_equal result.applied, after - before
  end

  private
    def signed(transaction, category, review: @review)
      transaction_id = transaction.respond_to?(:id) ? transaction.id : transaction
      category_id = category.respond_to?(:id) ? category.id : category
      { transaction_id: transaction_id, category_id: category_id, token: review.token_for(transaction_id, category_id) }
    end
    def create_backlog(count)
      Array.new(count) { |i| create_transaction(account: @account, name: "Backlog #{i}", date: i.days.ago.to_date).transaction }
    end
end
