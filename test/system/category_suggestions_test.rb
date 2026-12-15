require "application_system_test_case"

class CategorySuggestionsTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper, EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @user.family.accounts.each { |a| a.entries.delete_all }
    @category = categories(:food_and_drink)
    @transaction = create_transaction(account: accounts(:depository), name: "Starbucks").transaction
    use_ai_routes
    stub_ai(:categorize, returns: { categorizations: [ { transaction_id: @transaction.id, category_name: @category.name } ] })
    sign_in @user
  end

  test "Suggest waits for the job, then the broadcast loads the answer to accept" do
    visit transactions_category_suggestions_path
    click_on I18n.t("transactions.category_suggestions.index.suggest")

    assert_text I18n.t("transactions.category_suggestions.waiting.message")
    assert_selector "turbo-cable-stream-source[connected]", visible: :all

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_text I18n.t("transactions.category_suggestions.suggestions.heading", count: 1)
    assert_nil @transaction.reload.category_id

    click_on I18n.t("transactions.category_suggestions.suggestions.accept_all", count: 1)

    assert_text I18n.t("transactions.category_suggestions.accept.applied", count: 1)
    assert_equal @category.id, @transaction.reload.category_id
  end

  test "Stop leaves the backlog as it was" do
    visit transactions_category_suggestions_path
    click_on I18n.t("transactions.category_suggestions.index.suggest")
    click_on I18n.t("transactions.category_suggestions.waiting.stop")

    assert_text I18n.t("transactions.category_suggestions.show.stopped")
    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert Family::CategorySuggestionRequest.sole.cancelled?
    assert_nil @transaction.reload.category_id
  end

  test "Suggest again after Stop starts a new request" do
    visit transactions_category_suggestions_path
    click_on I18n.t("transactions.category_suggestions.index.suggest")
    click_on I18n.t("transactions.category_suggestions.waiting.stop")
    assert_text I18n.t("transactions.category_suggestions.show.stopped")

    click_on I18n.t("transactions.category_suggestions.index.suggest")

    assert_text I18n.t("transactions.category_suggestions.waiting.message")
    assert_equal 1, Family::CategorySuggestionRequest.pending.count
  end

  test "Suggest on a directly loaded stopped request starts a new request" do
    stopped = Family::CategorySuggestionRequest.create!(family: @user.family, user: @user, status: :cancelled)
    visit transactions_category_suggestion_path(stopped)
    assert_text I18n.t("transactions.category_suggestions.show.stopped")

    click_on I18n.t("transactions.category_suggestions.index.suggest")

    assert_text I18n.t("transactions.category_suggestions.waiting.message")
    assert_equal 1, Family::CategorySuggestionRequest.pending.count
  end
end
