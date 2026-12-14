require "test_helper"

class Family::CategorySuggestionRequestTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @family.accounts.each { |a| a.entries.delete_all }
    @account = accounts(:depository)
    @category = categories(:food_and_drink)
    use_ai_routes
    # The host's CATEGORIZATION_CONFIDENCE_THRESHOLD would override each test's family threshold.
    @confidence_threshold = ENV.delete("CATEGORIZATION_CONFIDENCE_THRESHOLD")
  end

  teardown do
    ENV["CATEGORIZATION_CONFIDENCE_THRESHOLD"] = @confidence_threshold if @confidence_threshold
  end

  test "the job stores the answer as id pairs and writes nothing to the transactions" do
    one = create_transaction(account: @account, name: "Starbucks").transaction
    two = create_transaction(account: @account, name: "Shell").transaction
    stub_answers({ transaction_id: one.id, category_name: @category.name }, { transaction_id: two.id, category_name: nil })
    request = start

    assert_no_difference "DataEnrichment.count" do
      perform_enqueued_jobs(only: Ai::GenerationJob)
    end

    assert request.reload.complete?
    assert_equal [ [ one.id, @category.id ] ], request.pairs
    assert_nil one.reload.category_id
    assert_not one.locked?(:category_id)
  end

  test "the job asks about the 25 newest of the requester's backlog" do
    backlog = Array.new(26) { |i| create_transaction(account: @account, name: "Backlog #{i}", date: i.days.ago.to_date).transaction }
    requests = answer_nothing

    start
    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_equal backlog.first(25).map(&:id).sort, sent_ids(requests).sort, "the oldest (26th) waits for the next run"
  end

  test "answers naming an unknown category, no category or a transaction not sent are dropped" do
    one = create_transaction(account: @account, name: "One").transaction
    two = create_transaction(account: @account, name: "Two").transaction
    unsent = create_transaction(account: accounts(:credit_card), name: "Not sent", category: @category).transaction
    stub_answers({ transaction_id: one.id, category_name: "Invented by the model" },
                 { transaction_id: two.id, category_name: @category.name },
                 { transaction_id: unsent.id, category_name: @category.name })
    request = start

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_equal [ [ two.id, @category.id ] ], request.reload.pairs
  end

  test "the batch is read from the requester's own backlog when the job runs" do
    member = users(:family_member)
    readable_only = create_transaction(account: accounts(:credit_card), name: "Read-only share").transaction
    annotatable = create_transaction(account: @account, name: "Full-control share").transaction
    requests = answer_nothing

    Family::CategorySuggestionRequest.find_or_start!(family: @family, user: member)
    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_includes sent_ids(requests), annotatable.id
    assert_not_includes sent_ids(requests), readable_only.id
  end

  test "each person has their own pending request, and a second start reuses it" do
    create_transaction(account: @account, name: "Coffee")
    mine = start

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      assert_equal mine, start
    end
    theirs = Family::CategorySuggestionRequest.find_or_start!(family: @family, user: users(:family_member))

    assert_not_equal mine, theirs
    assert_equal 2, Family::CategorySuggestionRequest.pending.count
  end

  test "only one pending request exists per person" do
    Family::CategorySuggestionRequest.create!(family: @family, user: @user)

    assert_raises(ActiveRecord::RecordNotUnique) do
      Family::CategorySuggestionRequest.create!(family: @family, user: @user)
    end
  end

  test "a start that loses the insert race reuses the winner's request" do
    winner = Family::CategorySuggestionRequest.create!(family: @family, user: @user)
    Family::CategorySuggestionRequest.stubs(:find_or_create_by!).raises(ActiveRecord::RecordNotUnique)

    assert_no_enqueued_jobs(only: Ai::GenerationJob) do
      assert_equal winner, start
    end
  end

  test "the job rechecks consent and fails with the router's reason without asking the model" do
    create_transaction(account: @account, name: "Coffee")
    requests = answer_nothing
    request = start
    @family.users.update_all(ai_enabled: false)

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_empty requests
    assert request.reload.failed?
    assert_equal "no_family_consent", request.error
  end

  # Ai::Generation#call would refuse too, but only once there is something to send: with the
  # backlog emptied meanwhile, only the job's own check tells the person AI was switched off.
  test "consent withdrawn with nothing left to send fails with the reason, not an empty answer" do
    txn = create_transaction(account: @account, name: "Coffee").transaction
    request = start
    @family.users.update_all(ai_enabled: false)
    txn.update!(category: @category)

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert request.reload.failed?
    assert_equal "no_family_consent", request.error
    assert_nil request.pairs
  end

  test "a provider failure stores a fixed code and logs the scrubbed detail" do
    create_transaction(account: @account, name: "Coffee")
    stub_ai(:categorize, raises: Ai::Error::Refused.new("upstream said sk-abcdefghijklmnopqrstuvwxyz123456"))
    request = start

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert request.reload.failed?
    assert_equal "generation_failed", request.error
    entry = DebugLogEntry.where(category: "category_suggestions", message: "AI category suggestion failed").sole
    assert_equal request.id, entry.metadata["suggestion_request_id"]
    assert_no_match(/abcdefghijklmnop/, entry.metadata["error_message"])
  end

  test "a request stopped before its job runs never asks the model or stores an answer" do
    create_transaction(account: @account, name: "Coffee")
    requests = answer_nothing
    request = start

    assert request.cancel!
    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_empty requests
    assert request.reload.cancelled?
    assert_nil request.pairs
    assert_not Ai::GenerationRun.exists?(family: @family)
  end

  test "a run whose request was deleted ends at its next step, and another person's run still answers" do
    create_transaction(account: @account, name: "Coffee")
    requests = answer_everything
    mine = start
    theirs = Family::CategorySuggestionRequest.find_or_start!(family: @family, user: users(:family_member))
    theirs.delete   # as the user's cascade or DataCleanerJob's week removes it

    assert_difference -> { Ai::GenerationRun.count }, -2 do
      assert_no_error_reported { perform_generation_steps }
    end

    assert_equal 1, requests.size
    assert mine.reload.complete?
    assert_equal 1, mine.pairs.size
  end

  test "a run whose request was deleted is ended by the sweep's give-up" do
    create_transaction(account: @account, name: "Coffee")
    requests = answer_nothing
    start.delete
    Ai::GenerationRun.where(family: @family).update_all(updated_at: (Ai::GenerationRun::IDLE_BEFORE_GIVE_UP + 1.day).ago)

    assert_difference -> { Ai::GenerationRun.count }, -1 do
      Ai::GenerationRun.sweep
    end
    assert_empty requests
  end

  test "an answer that arrives after Stop is not stored" do
    txn = create_transaction(account: @account, name: "Coffee").transaction
    request = start
    stub_ai(:categorize) do
      request.cancel!
      { categorizations: [ { transaction_id: txn.id, category_name: @category.name } ] }
    end

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert request.reload.cancelled?
    assert_nil request.pairs
  end

  test "a backlog emptied before the job runs completes with no pairs" do
    txn = create_transaction(account: @account, name: "Coffee").transaction
    requests = answer_nothing
    request = start
    txn.update!(category: @category)

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_empty requests
    assert request.reload.complete?
    assert_equal [], request.pairs
  end

  test "on a calibrated route the family's threshold withholds 0.49 and shows 0.50" do
    @family.update!(categorization_confidence_threshold: 0.5)
    below = create_transaction(account: @account, name: "Below").transaction
    at = create_transaction(account: @account, name: "At").transaction
    use_ai_routes(categorize: %w[jev/jev-latest])
    stub_ai(:categorize) { { below.id => { category: [ @category.name, 0.49 ] }, at.id => { category: [ @category.name, 0.50 ] } } }
    request = start

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_equal [ [ at.id, @category.id ] ], request.reload.pairs
  end

  test "a start that loses the race to a request already finished returns that request" do
    %i[failed complete].each do |status|
      winner = Family::CategorySuggestionRequest.create!(family: @family, user: @user, status:, pairs: [])
      Family::CategorySuggestionRequest.stubs(:find_or_create_by!).raises(ActiveRecord::RecordNotUnique)

      assert_no_difference "Family::CategorySuggestionRequest.count" do
        assert_equal winner, start, "a #{status} winner is the answer to the click"
      end
      Family::CategorySuggestionRequest.unstub(:find_or_create_by!)
    end
  end

  test "a batch larger than the route takes per call is asked across steps and stored whole" do
    use_ai_model_settings(batch_size: 10)
    backlog = Array.new(25) { |i| create_transaction(account: @account, name: "Backlog #{i}", date: i.days.ago.to_date).transaction }
    requests = stub_ai(:categorize) { |r| { categorizations: ids_in(r).map { { transaction_id: _1, category_name: @category.name } } } }
    request = start
    Turbo::StreamsChannel.expects(:broadcast_replace_to).once

    perform_generation_step
    assert request.reload.pending?, "the first step's answer is kept, but the request waits for the rest"
    assert_equal 10, request.pairs.size

    perform_generation_steps
    assert_equal [ 10, 10, 5 ], requests.map { ids_in(_1).size }
    assert_equal backlog.map(&:id).sort, sent_ids(requests).sort, "every transaction is asked once"
    assert request.reload.complete?
    assert_equal backlog.map(&:id).sort, request.pairs.map(&:first).sort
    assert_equal backlog.map(&:id).sort, request.asked_transaction_ids.sort
  end

  test "Stop between steps ends the run without asking again or keeping an answer" do
    use_ai_model_settings(batch_size: 10)
    create_backlog(25)
    requests = stub_ai(:categorize) { |r| { categorizations: ids_in(r).map { { transaction_id: _1, category_name: @category.name } } } }
    request = start

    perform_generation_step
    assert request.cancel!
    perform_generation_steps

    assert_equal 1, requests.size
    assert request.reload.cancelled?
    assert_nil request.pairs
    assert_not Ai::GenerationRun.exists?(family: @family)
  end

  test "a later step never sends a transaction on an account the person can no longer annotate" do
    member = users(:family_member)
    use_ai_model_settings(batch_size: 10)
    other = @family.accounts.create!(name: "Shared later", balance: 0, currency: "USD", accountable: Depository.new)
    share = AccountShare.create!(account: other, user: member, permission: "full_control", include_in_finances: true)
    kept = Array.new(15) { |i| create_transaction(account: @account, name: "Kept #{i}").transaction.id }
    lost = Array.new(10) { |i| create_transaction(account: other, name: "Lost #{i}").transaction.id }
    requests = answer_everything
    request = Family::CategorySuggestionRequest.find_or_start!(family: @family, user: member)

    perform_generation_step
    first_step = sent_ids(requests)
    assert (lost - first_step).any?, "some of the account's transactions are left for a later step"
    share.update!(permission: "read_only")
    perform_generation_steps

    later_steps = sent_ids(requests) - first_step
    assert_empty later_steps & lost, "the downgraded account's transactions are never sent after the downgrade"
    assert_equal (kept - first_step).sort, later_steps.sort
    assert request.reload.complete?
  end

  test "a later step that fails keeps the answer the earlier steps stored" do
    use_ai_model_settings(batch_size: 10)
    create_backlog(25)
    first_step = nil
    stub_ai(:categorize) do |r|
      raise Ai::Error::Refused, "provider refused" if first_step

      first_step = ids_in(r)

      { categorizations: ids_in(r).map { { transaction_id: _1, category_name: @category.name } } }
    end
    request = start

    perform_generation_steps

    assert request.reload.complete?, "a partial answer is shown, not hidden behind a failure"
    assert_equal 10, first_step.size
    assert_equal first_step.sort, request.pairs.map(&:first).sort
    assert_nil request.error
    assert_equal 15, Family::CategorySuggestionReview.new(@family, user: @user).batch(request).remaining
  end

  test "a later step that fails after an earlier step was answered with nothing completes with no pairs" do
    use_ai_model_settings(batch_size: 10)
    create_backlog(25)
    first_step = nil
    stub_ai(:categorize) do |r|
      raise Ai::Error::Refused, "provider refused" if first_step

      first_step = ids_in(r)

      { categorizations: ids_in(r).map { { transaction_id: _1, category_name: nil } } }
    end
    request = start

    perform_generation_steps

    assert request.reload.complete?, "the model answered, so the person sees none rather than an error"
    assert_equal [], request.pairs
    assert_nil request.error
    assert_equal first_step.sort, request.asked_transaction_ids.sort
    assert_equal 15, Family::CategorySuggestionReview.new(@family, user: @user).batch(request).remaining
  end

  # With nothing to show, why AI stopped (consent withdrawn, no route) is the useful answer.
  test "a later step that finds AI unavailable after an earlier step was answered with nothing is failed with the reason" do
    use_ai_model_settings(batch_size: 10)
    create_backlog(25)
    first_step = nil
    stub_ai(:categorize) do |r|
      raise Ai::Error::Unavailable.new(:no_family_consent) if first_step

      first_step = ids_in(r)

      { categorizations: ids_in(r).map { { transaction_id: _1, category_name: nil } } }
    end
    request = start

    perform_generation_steps

    assert request.reload.failed?
    assert_equal "no_family_consent", request.error
  end

  test "a later step that finds AI unavailable after an earlier step stored answers completes with them" do
    use_ai_model_settings(batch_size: 10)
    create_backlog(25)
    first_step = nil
    stub_ai(:categorize) do |r|
      raise Ai::Error::Unavailable.new(:no_family_consent) if first_step

      first_step = ids_in(r)

      { categorizations: ids_in(r).map { { transaction_id: _1, category_name: @category.name } } }
    end
    request = start

    perform_generation_steps

    assert request.reload.complete?
    assert_equal first_step.sort, request.pairs.map(&:first).sort
  end

  test "a first step that fails is failed, with nothing stored" do
    create_backlog(3)
    stub_ai(:categorize, raises: Ai::Error::Refused.new("provider refused"))
    request = start

    perform_generation_steps

    assert request.reload.failed?
    assert_equal "generation_failed", request.error
    assert_nil request.pairs
  end

  test "a transaction the model could not be asked about stays counted as remaining" do
    asked, too_long = create_backlog(2)
    stub_ai(:categorize) do |r|
      raise Ai::Error::ContextTooLong, "too long" if ids_in(r).include?(too_long.id)

      { categorizations: ids_in(r).map { { transaction_id: _1, category_name: @category.name } } }
    end
    request = start

    perform_generation_steps

    assert request.reload.complete?
    assert_equal [ asked.id ], request.asked_transaction_ids
    assert_equal 1, Family::CategorySuggestionReview.new(@family, user: @user).batch(request).remaining
  end

  # Review answers are shown, never applied, and the Suggest estimate prices one model, so a
  # review run is never shadow-compared; the write path's run at the same rate still is.
  test "a review run is not shadow-compared, while a categorize run at the same rate is" do
    @family.update!(categorization_shadow_rate: 1.0)
    txn = create_transaction(account: @account, name: "Coffee").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })
    request = start

    assert_no_enqueued_jobs only: Ai::ShadowJob do
      perform_enqueued_jobs(only: Ai::GenerationJob)
    end
    assert request.reload.complete?

    @family.auto_categorize_transactions_later(Transaction.where(id: txn.id))
    assert_enqueued_jobs 1, only: Ai::ShadowJob do
      perform_enqueued_jobs(only: Ai::GenerationJob)
    end
  end

  test "a categorize run without a request id still reaches the write path" do
    txn = create_transaction(account: @account, name: "Coffee").transaction
    stub_answers({ transaction_id: txn.id, category_name: @category.name })

    @family.auto_categorize_transactions_later(Transaction.where(id: txn.id))
    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert_equal @category.id, txn.reload.category_id
    assert txn.locked?(:category_id)
    assert_equal 0, Family::CategorySuggestionRequest.count
  end

  test "the answer is broadcast as a frame pointing at the stored result, after commit" do
    create_transaction(account: @account, name: "Coffee")
    answer_nothing
    request = start
    html = nil
    Turbo::StreamsChannel.expects(:broadcast_replace_to).with do |*args|
      options = args.last
      html = options[:html]
      args.first == request && options[:target] == ActionView::RecordIdentifier.dom_id(request)
    end

    perform_enqueued_jobs(only: Ai::GenerationJob)

    assert request.reload.complete?
    assert_includes html, %(src="#{request.location}")
  end

  private
    def start = Family::CategorySuggestionRequest.find_or_start!(family: @family, user: @user)

    def create_backlog(count)
      Array.new(count) { |i| create_transaction(account: @account, name: "Backlog #{i}", date: i.days.ago.to_date).transaction }
    end

    # One step of the run: only the jobs queued now, not the step each one queues.
    def perform_generation_step = perform_enqueued_jobs(only: Ai::GenerationJob)

    # Bounded, so a run that keeps asking fails the test instead of hanging it.
    def perform_generation_steps(limit: 10)
      limit.times do
        return unless enqueued_jobs.any? { _1[:job] == Ai::GenerationJob }

        perform_generation_step
      end
      flunk "the run was still asking after #{limit} steps"
    end

    def stub_answers(*answers)
      stub_ai(:categorize, returns: { categorizations: answers })
    end

    # Answers every transaction a request carries with no category.
    def answer_nothing
      stub_ai(:categorize) { |request| { categorizations: ids_in(request).map { { transaction_id: _1, category_name: nil } } } }
    end

    def sent_ids(requests) = requests.flat_map { ids_in(_1) }

    # Answers every transaction a request carries with the test category.
    def answer_everything
      stub_ai(:categorize) { |r| { categorizations: ids_in(r).map { { transaction_id: _1, category_name: @category.name } } } }
    end

    def ids_in(request)
      request.schema.dig(:properties, :categorizations, :items, :properties, :transaction_id, :enum)
    end
end
