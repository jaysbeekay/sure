require "test_helper"

class Family::AutoCategorizerSuggestTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(name: "Suggest test", balance: 100, currency: "USD", accountable: Depository.new)
    @category = @family.categories.create!(name: "Suggested category")
    use_ai_routes
    # The host's CATEGORIZATION_CONFIDENCE_THRESHOLD would override each test's family threshold.
    @confidence_threshold = ENV.delete("CATEGORIZATION_CONFIDENCE_THRESHOLD")
  end

  teardown do
    ENV["CATEGORIZATION_CONFIDENCE_THRESHOLD"] = @confidence_threshold if @confidence_threshold
  end

  test "returns transaction and category pairs and writes nothing" do
    txn1 = create_transaction(account: @account, name: "McDonalds").transaction
    txn2 = create_transaction(account: @account, name: "Netflix").transaction
    stub_answers({ transaction_id: txn1.id, category_name: @category.name },
                 { transaction_id: txn2.id, category_name: @category.name })

    before = snapshot(txn1, txn2)

    pairs = nil
    assert_no_difference [ "DataEnrichment.count", "DebugLogEntry.count" ] do
      pairs = Family::AutoCategorizer.new(@family, transaction_ids: [ txn1.id, txn2.id ]).suggest
    end

    assert_equal [ [ txn1, @category ], [ txn2, @category ] ].sort_by { |t, _| t.id }, pairs.sort_by { |t, _| t.id }
    assert_equal before, snapshot(txn1, txn2), "category_id, locked_attributes and updated_at must be unchanged"
    assert_nil txn1.reload.category_id
    assert_not txn1.locked?(:category_id)
  end

  test "drops answers naming a category the family does not have, or no category" do
    txn1 = create_transaction(account: @account, name: "One").transaction
    txn2 = create_transaction(account: @account, name: "Two").transaction
    txn3 = create_transaction(account: @account, name: "Three").transaction
    stub_answers({ transaction_id: txn1.id, category_name: "Invented by the model" },
                 { transaction_id: txn2.id, category_name: nil },
                 { transaction_id: txn3.id, category_name: @category.name })

    pairs = Family::AutoCategorizer.new(@family, transaction_ids: [ txn1.id, txn2.id, txn3.id ]).suggest

    assert_equal [ [ txn3, @category ] ], pairs
  end

  test "ignores an answer for a transaction that was not asked about" do
    asked = create_transaction(account: @account, name: "Asked").transaction
    unasked = create_transaction(account: @account, name: "Unasked").transaction
    stub_answers({ transaction_id: asked.id, category_name: nil },
                 { transaction_id: unasked.id, category_name: @category.name })

    assert_empty Family::AutoCategorizer.new(@family, transaction_ids: [ asked.id ]).suggest
  end

  test "does not offer a transaction from another family" do
    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: foreign_account, name: "Foreign").transaction
    stub_ai(:categorize) { flunk "the model shouldn't be asked" }

    assert_empty Family::AutoCategorizer.new(@family, transaction_ids: [ foreign.id ]).suggest
  end

  test "leaves out a transaction whose category is locked, as the write path does" do
    open_txn = create_transaction(account: @account, name: "Open").transaction
    locked = create_transaction(account: @account, name: "Locked").transaction
    locked.lock_attr!(:category_id)
    requests = answer_nothing

    Family::AutoCategorizer.new(@family, transaction_ids: [ open_txn.id, locked.id ]).suggest

    assert_equal [ open_txn.id ], sent_ids(requests)
  end

  test "sends all of exactly 25 transactions" do
    ids = create_transactions(25)
    requests = answer_nothing

    Family::AutoCategorizer.new(@family, transaction_ids: ids).suggest

    assert_equal ids.sort, sent_ids(requests).sort
  end

  test "refuses 26 transactions without calling the model" do
    ids = create_transactions(26)
    stub_ai(:categorize) { flunk "the model shouldn't be asked" }

    error = assert_raises(Family::AutoCategorizer::Error) do
      Family::AutoCategorizer.new(@family, transaction_ids: ids).suggest
    end

    assert_match(/25/, error.message)
  end

  test "raises without calling anything when no AI is configured" do
    use_no_ai
    stub_ai(:categorize) { flunk "the model shouldn't be asked" }
    txn = create_transaction(account: @account, name: "Coffee").transaction

    assert_raises(Family::AutoCategorizer::Error) do
      Family::AutoCategorizer.new(@family, transaction_ids: [ txn.id ]).suggest
    end
  end

  test "raises when the family has no categories, without calling the model" do
    @family.categories.destroy_all
    txn = create_transaction(account: @account, name: "Coffee").transaction
    stub_ai(:categorize) { flunk "the model shouldn't be asked" }

    assert_raises(Family::AutoCategorizer::Error) do
      Family::AutoCategorizer.new(@family, transaction_ids: [ txn.id ]).suggest
    end
  end

  test "records a debug entry and raises when the model fails" do
    txn = create_transaction(account: @account, name: "Coffee").transaction
    stub_ai(:categorize, raises: Ai::Error::Refused.new("upstream exploded"))

    error = assert_raises(Family::AutoCategorizer::Error) do
      Family::AutoCategorizer.new(@family, transaction_ids: [ txn.id ]).suggest
    end
    assert_match(/upstream exploded/, error.message)

    entry = DebugLogEntry.where(message: "AI category suggestion failed").sole
    assert_equal "auto_categorization", entry.category
    assert_equal "error", entry.level
    assert_equal @family, entry.family
    assert_equal [ txn.id ], entry.metadata["requested_transaction_ids"]
  end

  test "never queues a shadow run, even when sampling is on" do
    @family.update!(categorization_shadow_rate: 1.0)
    txn = create_transaction(account: @account, name: "Coffee").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })

    assert_no_enqueued_jobs(only: Ai::ShadowJob) do
      Family::AutoCategorizer.new(@family, transaction_ids: [ txn.id ]).suggest
    end
  end

  test "withholds a calibrated answer below the confidence threshold" do
    @family.update!(categorization_confidence_threshold: 0.8)
    low = create_transaction(account: @account, name: "Low").transaction
    high = create_transaction(account: @account, name: "High").transaction
    use_ai_routes(categorize: %w[jev/jev-latest])
    stub_ai(:categorize) { { low.id => { category: [ @category.name, 0.5 ] }, high.id => { category: [ @category.name, 0.9 ] } } }

    pairs = Family::AutoCategorizer.new(@family, transaction_ids: [ low.id, high.id ]).suggest

    assert_equal [ [ high, @category ] ], pairs
  end

  private
    def stub_answers(*answers)
      stub_ai(:categorize, returns: { categorizations: answers })
    end

    # Answers every transaction a request carries with no category.
    def answer_nothing
      stub_ai(:categorize) { |request| { categorizations: ids_in(request).map { { transaction_id: _1, category_name: nil } } } }
    end

    def sent_ids(requests) = requests.flat_map { ids_in(_1) }

    def ids_in(request)
      request.schema.dig(:properties, :categorizations, :items, :properties, :transaction_id, :enum)
    end

    def snapshot(*transactions)
      transactions.map do |t|
        t.reload
        [ t.id, t.category_id, t.locked_attributes, t.updated_at ]
      end
    end

    def create_transactions(count)
      Array.new(count) { |i| create_transaction(account: @account, name: "Bulk #{i}").transaction.id }
    end
end
