require "test_helper"

# The review's side of Family::AutoCategorizer (Family::CategorySuggestionRequest runs it in a job).
class Family::AutoCategorizerSuggestTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(name: "Suggest test", balance: 100, currency: "USD", accountable: Depository.new)
    @category = @family.categories.create!(name: "Suggested category")
    use_ai_routes
  end

  test "builds a generation over exactly 25 transactions" do
    ids = create_transactions(25)

    generation = Family::AutoCategorizer.new(@family, transaction_ids: ids).suggestion_generation

    assert_equal ids.sort, generation.items.map { _1[:id] }.sort
  end

  test "refuses 26 transactions" do
    error = assert_raises(Family::AutoCategorizer::Error) do
      Family::AutoCategorizer.new(@family, transaction_ids: create_transactions(26)).suggestion_generation
    end

    assert_match(/25/, error.message)
  end

  test "leaves out a locked transaction or another family's, as the write path does" do
    open_txn = create_transaction(account: @account, name: "Open").transaction
    locked = create_transaction(account: @account, name: "Locked").transaction
    locked.lock_attr!(:category_id)
    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: foreign_account, name: "Foreign").transaction

    generation = Family::AutoCategorizer.new(@family, transaction_ids: [ open_txn.id, locked.id, foreign.id ]).suggestion_generation

    assert_equal [ open_txn.id ], generation.items.map { _1[:id] }
    assert_nil Family::AutoCategorizer.new(@family, transaction_ids: [ locked.id, foreign.id ]).suggestion_generation
  end

  test "raises when the family has no categories" do
    @family.categories.destroy_all
    txn = create_transaction(account: @account, name: "Coffee").transaction

    assert_raises(Family::AutoCategorizer::Error) do
      Family::AutoCategorizer.new(@family, transaction_ids: [ txn.id ]).suggestion_generation
    end
  end

  private
    def create_transactions(count)
      Array.new(count) { |i| create_transaction(account: @account, name: "Bulk #{i}").transaction.id }
    end
end
