require "test_helper"

class Transactions::CategorySuggestionsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    @family = @user.family
    @family.accounts.each { |a| a.entries.delete_all }
    @account = accounts(:depository)
    @category = categories(:food_and_drink)
    @other_category = categories(:income)
    use_ai_routes
  end

  # preview gate

  test "every action redirects users without preview access, and does nothing" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))
    txn = create_transaction(account: @account, name: "Coffee").transaction
    stub_ai(:categorize) { flunk "the model shouldn't be asked" }

    get transactions_category_suggestions_url
    assert_redirected_to root_path

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post transactions_category_suggestions_url
    end
    assert_redirected_to root_path

    assert_no_difference "DataEnrichment.count" do
      post accept_transactions_category_suggestions_url,
           params: { suggestions: { "0" => { transaction_id: txn.id, category_id: @category.id } } }
    end
    assert_redirected_to root_path
    assert_nil txn.reload.category_id
  end

  # entry point

  test "the transactions menu links to the review page for preview users with a backlog" do
    create_transaction(account: @account, name: "Coffee")

    get transactions_url

    assert_select "a[href='#{transactions_category_suggestions_path}']", count: 1
  end

  test "the transactions menu does not show the link without preview access" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))
    create_transaction(account: @account, name: "Coffee")

    get transactions_url

    assert_select "a[href='#{transactions_category_suggestions_path}']", count: 0
  end

  test "the transactions menu does not show the link when nothing is uncategorized" do
    get transactions_url

    assert_select "a[href='#{transactions_category_suggestions_path}']", count: 0
  end

  # index

  test "index shows the backlog count and the cost of one batch, capped at 25" do
    create_backlog(26)
    use_ai_routes(categorize: %w[openai/gpt-4.1-mini])
    LlmUsage.expects(:estimate_auto_categorize_cost).with { |transaction_count:, **| transaction_count == 25 }.returns(0.0123)

    get transactions_category_suggestions_url

    assert_response :success
    assert_match I18n.t("transactions.category_suggestions.index.backlog", count: 26), response.body
    assert_match "0.0123", response.body
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "index says there is no pricing rather than inventing a cost" do
    create_backlog(2)
    use_ai_routes(categorize: %w[openai/gpt-4.1-mini])
    LlmUsage.stubs(:estimate_auto_categorize_cost).returns(nil)

    get transactions_category_suggestions_url

    assert_response :success
    assert_no_match(/~\$/, response.body)
    assert_match I18n.t("transactions.category_suggestions.index.cost_unavailable"), response.body
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "index with no provider explains and offers no button" do
    use_no_ai
    create_backlog(2)

    get transactions_category_suggestions_url

    assert_response :success
    assert_match I18n.t("transactions.category_suggestions.index.no_provider"), response.body
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest"), count: 0
  end

  test "index with an empty backlog says so and offers no button" do
    get transactions_category_suggestions_url

    assert_response :success
    assert_match I18n.t("transactions.category_suggestions.index.empty_title"), response.body
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest"), count: 0
  end

  # create

  test "create stores a pending request, queues exactly one job and shows a waiting frame" do
    create_backlog(2)
    stub_ai(:categorize) { flunk "the model is asked by the job, not the request" }

    assert_difference "Family::CategorySuggestionRequest.count", 1 do
      assert_enqueued_jobs 1, only: Ai::GenerationJob do
        post transactions_category_suggestions_url
      end
    end

    suggestion_request = Family::CategorySuggestionRequest.sole
    assert suggestion_request.pending?
    assert_equal @user, suggestion_request.user
    assert_response :success
    assert_match I18n.t("transactions.category_suggestions.waiting.message"), response.body
    assert_select "turbo-cable-stream-source"
    assert_select "[data-ai-suggestion-url-value=?]", transactions_category_suggestion_path(suggestion_request)
    assert_select "form[action=?] input[name=_method][value=delete]", transactions_category_suggestion_path(suggestion_request)
  end

  test "a second create reuses the pending request" do
    create_backlog(2)

    assert_enqueued_jobs 1, only: Ai::GenerationJob do
      post transactions_category_suggestions_url
      post transactions_category_suggestions_url
    end

    assert_equal 1, Family::CategorySuggestionRequest.count
  end

  test "a create that loses the race to a simultaneous one shows the winner's request" do
    create_backlog(2)
    winner = Family::CategorySuggestionRequest.create!(family: @family, user: @user)
    Family::CategorySuggestionRequest.stubs(:find_or_create_by!).raises(ActiveRecord::RecordNotUnique)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post transactions_category_suggestions_url
    end

    assert_response :success
    assert_equal [ winner ], Family::CategorySuggestionRequest.all.to_a
    assert_select "[data-ai-suggestion-url-value=?]", transactions_category_suggestion_path(winner)
  end

  test "index shows the person's pending request instead of a second Suggest button" do
    create_backlog(2)
    post transactions_category_suggestions_url

    get transactions_category_suggestions_url

    assert_match I18n.t("transactions.category_suggestions.waiting.message"), response.body
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest"), count: 0
  end

  test "a create that loses the race to a finished one shows the winner's answer" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    winner = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    Family::CategorySuggestionRequest.stubs(:find_or_create_by!).raises(ActiveRecord::RecordNotUnique)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post transactions_category_suggestions_url
    end

    assert_response :success
    assert_equal [ winner ], Family::CategorySuggestionRequest.all.to_a
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{txn.id}']", count: 1
  end

  test "a create that loses the race to a failed one shows the failure, not stored rows" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    winner = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :failed, pairs: [ [ txn.id, @category.id ] ])
    Family::CategorySuggestionRequest.stubs(:find_or_create_by!).raises(ActiveRecord::RecordNotUnique)

    post transactions_category_suggestions_url

    assert_response :success
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(winner)}", count: 0
    assert_match I18n.t("transactions.category_suggestions.suggestions.failed"), response.body
  end

  # A finished answer stays reachable until its rows are dealt with, so nobody pays for a re-run.

  test "index shows the person's finished answer with its rows" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    start_suggestion

    get transactions_category_suggestions_url

    assert_response :success
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{txn.id}']", count: 1
    assert_select "form[action=?][data-turbo-frame=category_suggestions] button", transactions_category_suggestions_path,
                  text: I18n.t("transactions.category_suggestions.show.suggest_again")
  end

  test "index shows the latest answer, and a failed re-run after it does not hide it" do
    older = create_transaction(account: @account, name: "Starbucks").transaction
    newer = create_transaction(account: @account, name: "Shell").transaction
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ older.id, @category.id ] ], created_at: 3.hours.ago)
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ newer.id, @category.id ] ], created_at: 2.hours.ago)
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :failed, created_at: 1.hour.ago)

    get transactions_category_suggestions_url

    assert_select "input[type=hidden][name$='[transaction_id]']", count: 1
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{newer.id}']", count: 1
  end

  test "a newer answer supersedes an older one even when the newer has no rows left" do
    older = create_transaction(account: @account, name: "Starbucks").transaction
    newer = create_transaction(account: @account, name: "Shell").transaction
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ older.id, @category.id ] ], created_at: 2.hours.ago)
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ newer.id, @category.id ] ], created_at: 1.hour.ago)
    newer.update!(category: @other_category)

    get transactions_category_suggestions_url

    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "index builds the answer's batch once" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    Family::CategorySuggestionReview.any_instance.expects(:batch).once
      .returns(Family::CategorySuggestionReview::Batch.new(pairs: [ [ txn, @category ] ], remaining: 0))

    get transactions_category_suggestions_url

    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{txn.id}']", count: 1
  end

  test "index does not show a stored answer once AI is unavailable to the family" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    request = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    use_no_ai

    get transactions_category_suggestions_url

    assert_response :success
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(request)}", count: 0
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_match I18n.t("transactions.category_suggestions.index.no_provider"), response.body
  end

  test "create does not show a stored answer once AI is unavailable to the family" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    use_no_ai

    post transactions_category_suggestions_url

    assert_response :unprocessable_entity
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
  end

  test "the answer offers Suggest again with the next run's cost" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    request = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    use_ai_routes(categorize: %w[openai/gpt-4.1-mini])
    LlmUsage.stubs(:estimate_auto_categorize_cost).returns(0.0123)

    get transactions_category_suggestion_url(request)

    assert_select "button", text: I18n.t("transactions.category_suggestions.show.suggest_again"), count: 1
    assert_match "0.0123", response.body
  end

  test "show lists no stored rows to accept once AI is unavailable to the family" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    request = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    use_no_ai

    get transactions_category_suggestion_url(request)

    assert_response :success
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_select "button[name=only]", count: 0
    assert_match I18n.t("transactions.category_suggestions.index.no_provider"), response.body
    assert_no_match I18n.t("transactions.category_suggestions.suggestions.none"), response.body
  end

  test "the answer offers no Suggest again without a provider" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    request = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])
    use_no_ai

    get transactions_category_suggestion_url(request)

    assert_select "button", text: I18n.t("transactions.category_suggestions.show.suggest_again"), count: 0
  end

  test "index does not show an answer whose rows were all categorised since" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    create_backlog(1)
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    answered = start_suggestion
    txn.update!(category: @other_category)

    get transactions_category_suggestions_url

    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(answered)}", count: 0
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "index does not show a failed request's stored rows as an answer" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    Family::CategorySuggestionRequest.create!(family: @family, user: @user, status: :failed, pairs: [ [ txn.id, @category.id ] ])

    get transactions_category_suggestions_url

    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "index does not show an answer filed under another family" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    Family::CategorySuggestionRequest.create!(family: families(:empty), user: @user, status: :complete, pairs: [ [ txn.id, @category.id ] ])

    get transactions_category_suggestions_url

    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "index does not show another member's answer" do
    txn = create_transaction(account: @account, name: "Shared shop").transaction
    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    Family::CategorySuggestionRequest.create!(family: @family, user: member, status: :complete, pairs: [ [ txn.id, @category.id ] ])

    get transactions_category_suggestions_url

    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_select "button", text: I18n.t("transactions.category_suggestions.index.suggest")
  end

  test "Suggest again from an answer starts a new run, and index then shows it waiting" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    answered = start_suggestion

    assert_difference "Family::CategorySuggestionRequest.count", 1 do
      assert_enqueued_jobs 1, only: Ai::GenerationJob do
        post transactions_category_suggestions_url
      end
    end
    assert_select "[data-ai-suggestion-url-value]", count: 1
    assert_select "[data-ai-suggestion-url-value=?]", transactions_category_suggestion_path(answered), count: 0

    get transactions_category_suggestions_url

    assert_match I18n.t("transactions.category_suggestions.waiting.message"), response.body
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
  end

  # The backlog can empty between loading the page and pressing Suggest.
  test "create on an empty backlog shows the empty state and queues nothing" do
    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post transactions_category_suggestions_url
    end

    assert_response :success
    assert_select "h3, p", text: /#{Regexp.escape(I18n.t("transactions.category_suggestions.index.empty_title"))}/
    assert_equal 0, Family::CategorySuggestionRequest.count
  end

  test "create with no provider explains and queues nothing" do
    use_no_ai
    create_backlog(2)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      post transactions_category_suggestions_url
    end

    assert_response :unprocessable_entity
    assert_match I18n.t("transactions.category_suggestions.index.no_provider"), response.body
    assert_equal 0, Family::CategorySuggestionRequest.count
  end

  test "a request whose job could not be queued is failed straight away" do
    create_backlog(1)
    Ai::GenerationRun.stubs(:enqueue).raises(StandardError, "queue down")

    post transactions_category_suggestions_url

    assert Family::CategorySuggestionRequest.sole.failed?
    assert_match I18n.t("transactions.category_suggestions.suggestions.failed"), response.body
  end

  # show

  test "show renders one row per stored pair, each with a signed token, and writes nothing" do
    one = create_transaction(account: @account, name: "Starbucks").transaction
    two = create_transaction(account: @account, name: "Shell").transaction
    stub_answers({ transaction_id: one.id, category_name: @category.name },
                 { transaction_id: two.id, category_name: @other_category.name })
    suggestion_request = start_suggestion

    assert_no_difference "DataEnrichment.count" do
      get transactions_category_suggestion_url(suggestion_request)
    end

    assert_response :success
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(suggestion_request)}[target=_top]"
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 2
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{one.id}']", count: 1
    assert_select "input[type=hidden][name$='[category_id]'][value='#{@category.id}']", count: 1
    assert_select "input[name$='[token]']", count: 2
    assert_select "button[name=only]", count: 2
    assert_nil one.reload.category_id
    assert_nil two.reload.category_id
  end

  test "the rows show posts back are accepted" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    get transactions_category_suggestion_url(start_suggestion)
    token = css_select("input[name='suggestions[0][token]']").first["value"]

    post accept_transactions_category_suggestions_url,
         params: { suggestions: { "0" => { transaction_id: txn.id, category_id: @category.id, token: } } }

    assert_equal @category.id, txn.reload.category_id
  end

  test "show leaves out a pair whose transaction left the backlog since the answer" do
    one = create_transaction(account: @account, name: "Starbucks").transaction
    two = create_transaction(account: @account, name: "Shell").transaction
    stub_answers({ transaction_id: one.id, category_name: @category.name },
                 { transaction_id: two.id, category_name: @category.name })
    suggestion_request = start_suggestion
    one.update!(category: @other_category)

    get transactions_category_suggestion_url(suggestion_request)

    assert_select "input[type=hidden][name$='[transaction_id]']", count: 1
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{two.id}']", count: 1
  end

  test "show says so when the answer named no usable category" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: "Invented by the model" })

    get transactions_category_suggestion_url(start_suggestion)

    assert_response :success
    assert_select "input[type=hidden][name$='[transaction_id]']", count: 0
    assert_match I18n.t("transactions.category_suggestions.suggestions.none"), response.body
  end

  test "a failed job shows the fixed text, never the provider's" do
    create_backlog(1)
    stub_ai(:categorize, raises: Ai::Error::Refused.new("upstream exploded"))

    get transactions_category_suggestion_url(start_suggestion)

    assert_response :success
    assert_match I18n.t("transactions.category_suggestions.suggestions.failed"), response.body
    assert_no_match(/upstream exploded/, response.body)
  end

  test "a job that lost consent shows the router's reason" do
    create_backlog(1)
    suggestion_request = start_pending_suggestion
    @family.users.update_all(ai_enabled: false)
    perform_enqueued_jobs(only: Ai::GenerationJob)

    get transactions_category_suggestion_url(suggestion_request)

    assert_match ERB::Util.html_escape(Ai::Availability.unavailable(:categorize, :no_family_consent).message_for(@user)), response.body
  end

  test "a status probe answers with only the status" do
    txn = create_transaction(account: @account, name: "Secret shop").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })

    get transactions_category_suggestion_url(start_suggestion, format: :json)

    assert_response :success
    assert_equal({ "status" => "complete" }, response.parsed_body)
  end

  # destroy

  test "Stop cancels a pending request and a late job cannot revive it" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    suggestion_request = start_pending_suggestion

    delete transactions_category_suggestion_url(suggestion_request)

    assert_response :success
    assert suggestion_request.reload.cancelled?
    assert_match I18n.t("transactions.category_suggestions.show.stopped"), response.body
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(suggestion_request)} input[name=_method][value=delete]", count: 0

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert suggestion_request.reload.cancelled?
    assert_nil suggestion_request.pairs
  end

  test "Stop on a finished request changes nothing and reloads show" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    suggestion_request = start_suggestion

    delete transactions_category_suggestion_url(suggestion_request)

    assert_redirected_to transactions_category_suggestion_path(suggestion_request)
    assert suggestion_request.reload.complete?
    assert_equal [ [ txn.id, @category.id ] ], suggestion_request.pairs
  end

  # Members: account A is the credit card, which family_member may only read.

  test "a member never sees another member's request or a pair for an account they cannot annotate" do
    on_a = create_transaction(account: accounts(:credit_card), name: "Card shop").transaction
    on_shared = create_transaction(account: @account, name: "Shared shop").transaction
    stub_answers({ transaction_id: on_a.id, category_name: @category.name },
                 { transaction_id: on_shared.id, category_name: @category.name })
    admins = start_suggestion
    assert_includes admins.pairs, [ on_a.id, @category.id ]

    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member

    get transactions_category_suggestion_url(admins)
    assert_response :not_found
    delete transactions_category_suggestion_url(admins)
    assert_response :not_found
    assert admins.reload.complete?

    get transactions_category_suggestions_url
    assert_select "[data-ai-suggestion-url-value]", count: 0

    post transactions_category_suggestions_url
    members = Family::CategorySuggestionRequest.find_by!(user: member)
    assert_not_equal admins, members
    perform_enqueued_jobs(only: Ai::GenerationJob)

    get transactions_category_suggestion_url(members)
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{on_shared.id}']", count: 1
    assert_select "input[type=hidden][name$='[transaction_id]'][value='#{on_a.id}']", count: 0
  end

  test "the make-this-a-rule link prefills a rule matching the suggestion" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    get transactions_category_suggestion_url(start_suggestion)

    link = css_select("a").find { |a| a.text.strip == I18n.t("transactions.category_suggestions.suggestions.make_rule") }
    assert link, "each row offers a make-this-a-rule link"
    assert_equal new_rule_path(name: "Starbucks", action_type: "set_transaction_category", action_value: @category.id),
                 link["href"]

    get link["href"]

    assert_response :success
    assert_select "input[name='rule[name]'][value='Starbucks']"
    assert_select "select[name*='[condition_type]'] option[selected][value='transaction_name']"
    assert_select "input[name*='[value]'][value='Starbucks']"
    assert_select "select[name*='[action_type]'] option[selected][value='set_transaction_category']"
    assert_select "select[name*='[value]'] option[selected][value='#{@category.id}']"
  end

  # accept

  test "accept-all applies every posted row and the count equals the rows posted" do
    txns = Array.new(3) { |i| create_transaction(account: @account, name: "Row #{i}").transaction }

    assert_difference -> { Transaction.where(id: txns.map(&:id)).where.not(category_id: nil).count }, 3 do
      post accept_transactions_category_suggestions_url, params: { suggestions: rows_for(txns, @category) }
    end

    assert_redirected_to transactions_category_suggestions_path
    assert_equal I18n.t("transactions.category_suggestions.accept.applied", count: 3), flash[:notice]
    assert_nil flash[:alert]
  end

  test "accepting one row applies only that row" do
    one = create_transaction(account: @account, name: "One").transaction
    two = create_transaction(account: @account, name: "Two").transaction

    assert_difference -> { Transaction.where(id: [ one.id, two.id ]).where.not(category_id: nil).count }, 1 do
      post accept_transactions_category_suggestions_url,
           params: { only: two.id, suggestions: rows_for([ one, two ], @category) }
    end

    assert_nil one.reload.category_id
    assert_equal @category.id, two.reload.category_id
    assert_equal I18n.t("transactions.category_suggestions.accept.applied", count: 1), flash[:notice]
  end

  test "accepted rows are enriched as ai and locked" do
    txn = create_transaction(account: @account, name: "One").transaction

    post accept_transactions_category_suggestions_url, params: { suggestions: rows_for([ txn ], @category) }

    txn.reload
    assert txn.locked?(:category_id)
    assert_equal "ai", txn.data_enrichments.find_by!(attribute_name: "category_id").source
  end

  test "accept skips a row categorised meanwhile and does not overwrite it" do
    meanwhile = create_transaction(account: @account, name: "Meanwhile").transaction
    open_txn = create_transaction(account: @account, name: "Open").transaction
    meanwhile.update!(category: @other_category)

    post accept_transactions_category_suggestions_url, params: { suggestions: rows_for([ meanwhile, open_txn ], @category) }

    assert_equal @other_category.id, meanwhile.reload.category_id
    assert_equal @category.id, open_txn.reload.category_id
    assert_equal I18n.t("transactions.category_suggestions.accept.applied", count: 1), flash[:notice]
    assert_equal I18n.t("transactions.category_suggestions.accept.skipped", count: 1), flash[:alert]
  end

  test "accept applies nothing once AI is unavailable to the family" do
    txn = create_transaction(account: @account, name: "Starbucks").transaction
    rows = rows_for([ txn ], @category)
    use_no_ai

    assert_no_difference "DataEnrichment.count" do
      post accept_transactions_category_suggestions_url, params: { suggestions: rows }
    end

    assert_redirected_to transactions_category_suggestions_path
    assert_nil txn.reload.category_id
    assert_nil flash[:notice]
    assert_equal I18n.t("transactions.category_suggestions.accept.unavailable"), flash[:alert]
  end

  test "accept rejects a transaction from another family" do
    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: foreign_account, name: "Foreign").transaction

    assert_no_difference "DataEnrichment.count" do
      post accept_transactions_category_suggestions_url, params: { suggestions: rows_for([ foreign ], @category) }
    end

    assert_nil foreign.reload.category_id
    assert_nil flash[:notice]
    assert_equal I18n.t("transactions.category_suggestions.accept.skipped", count: 1), flash[:alert]
  end

  test "accept with nothing posted, or malformed params, changes nothing and does not raise" do
    assert_no_difference "DataEnrichment.count" do
      post accept_transactions_category_suggestions_url
      assert_redirected_to transactions_category_suggestions_path
      assert_equal I18n.t("transactions.category_suggestions.accept.none_selected"), flash[:alert]

      post accept_transactions_category_suggestions_url, params: { suggestions: "garbage" }
      assert_redirected_to transactions_category_suggestions_path
    end
  end

  private
    def start_pending_suggestion
      post transactions_category_suggestions_url
      Family::CategorySuggestionRequest.pending.find_by!(user: @user)
    end

    # The controller starts the request, then the job stores the answer: exactly
    # what the browser waits on before the broadcast reloads the frame.
    def start_suggestion
      suggestion_request = start_pending_suggestion
      perform_enqueued_jobs(only: Ai::GenerationJob)
      suggestion_request.reload
    end

    def create_backlog(count)
      Array.new(count) { |i| create_transaction(account: @account, name: "Backlog #{i}", date: i.days.ago.to_date).transaction }
    end

    def stub_answers(*answers)
      stub_ai(:categorize, returns: { categorizations: answers })
    end

    def rows_for(transactions, category)
      review = Family::CategorySuggestionReview.new(@family, user: @user)
      transactions.each_with_index.to_h do |t, i|
        [ i.to_s, { transaction_id: t.id, category_id: category.id, token: review.token_for(t.id, category.id) } ]
      end
    end
end
