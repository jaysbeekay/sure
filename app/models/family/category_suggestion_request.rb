# One press of Suggest on the AI category suggestions review. The controller starts its job, the
# job stores the model's [transaction, category] answers here without applying them, and the
# browser reloads #show from a broadcast frame: a broadcast can't carry a form's authenticity
# token, and the form signs each row for the person reviewing it.
#
# Runs under :categorize, whose requester is Family::AutoCategorizer; its from_ai_job hands a run
# carrying `suggestion_request_id:` to this class.
class Family::CategorySuggestionRequest < ApplicationRecord
  include Ai::Requester
  ai_feature :categorize

  belongs_to :family
  belongs_to :user

  enum :status, { pending: "pending", complete: "complete", failed: "failed", cancelled: "cancelled" }

  after_update_commit :deliver_result_broadcast

  # One pending request per person: a second click reuses the row, and the unique index is the
  # backstop when two clicks insert at once. A new row and its generation run commit together, so
  # a process that dies in between leaves neither.
  def self.find_or_start!(family:, user:)
    transaction do
      find_or_create_by!(family:, user:, status: :pending).tap { _1.start_run if _1.previously_new_record? }
    end
  rescue ActiveRecord::RecordNotUnique
    find_by!(family:, user:, status: :pending)
  end

  # The run holds just this request. Reading it moves the window's cursor past it, so the job ends
  # the run after this step instead of asking again.
  def self.from_ai_job(window:, family_id:, id:)
    window.take_matching { |ids| where(id: ids, family_id:).pending.pluck(:id) }
    find_by!(id:, family_id:)
  end

  # Its own savepoint, so a run that can't be written leaves the new row to be marked failed.
  def start_run
    self.class.transaction(requires_new: true) do
      Ai::GenerationRun.enqueue(:categorize, family:, ids: [ id ], suggestion_request_id: id)
    end
  rescue StandardError => error
    Rails.error.report(error, handled: true, context: { feature: "categorize", suggestion_request_id: id })
    update!(status: :failed, error: "generation_failed")
  end

  # The requester protocol. The job rechecks consent here: AI may have been switched off between
  # the click and the worker picking the job up. The batch is read now, from this person's
  # backlog, so a transaction categorised or put out of their reach meanwhile isn't sent.
  def ai_generation
    return unless pending?

    availability = Ai.availability(:categorize, family:)
    raise Ai::Error::Unavailable.new(availability.reason) unless availability.available?

    categorizer.suggestion_generation
  end

  # Under the row lock, so a Stop that lands while the answer is in flight wins: a cancelled
  # request keeps its status and never stores an answer.
  def apply_ai(result)
    answered = categorizer.suggested_pairs(result)
    stored = with_lock { pending? && update!(pairs: answered, status: :complete, error: nil) }
    stored ? answered.size : 0
  end

  # The run ended without an answer to store: the backlog emptied before the job read it. Skips
  # the lock once apply_ai has stored an answer: its reload would forget the status change the
  # commit's broadcast reads.
  def ai_finished(_count)
    return unless pending?

    with_lock { update!(pairs: [], status: :complete) if pending? }
  end

  def ai_failed(error)
    return if error.is_a?(Ai::Error::Cancelled)

    # Only a router reason is safe to show. Provider text can quote a transaction back, so it
    # goes to support logs under the request's id.
    code = error.is_a?(Ai::Error::Unavailable) ? error.reason.to_s : "generation_failed"
    DebugLogEntry.capture(
      category: "category_suggestions", level: "error", message: "AI category suggestion failed",
      source: self.class.name, family:, user:,
      metadata: { error_class: error.class.name, error_message: Ai::Instrumentation::Redactor.scrub(error.message).truncate(500),
                  suggestion_request_id: id }
    )

    with_lock { update!(status: :failed, error: code) if pending? }
  end

  # Asks the database, not this object, so a request already sent sees a Stop made meanwhile.
  def ai_cancelled? = self.class.cancelled.exists?(id)

  # Stop is cooperative: the row is marked, never a request interrupted, and an answer that
  # arrived first stays. True when this call stopped it.
  def cancel!
    with_lock { pending? && update!(status: :cancelled) }
  end

  def ai_correlation_id = "category_suggestion_request:#{id}"

  # The URL the broadcast frame reloads. A normal request renders the answer with a valid
  # authenticity token; the frame's src is safe to fetch twice.
  def location
    Rails.application.routes.url_helpers.transactions_category_suggestion_path(self)
  end

  def broadcast_result
    target = ActionView::RecordIdentifier.dom_id(self)
    frame = ApplicationController.helpers.turbo_frame_tag(target, src: location)
    broadcast_replace_to self, target:, html: frame
  end

  # apply_ai and ai_failed run inside the generation job's transaction. Wait for that transaction
  # to commit before publishing a frame the browser will load, and keep a cable failure from
  # deciding whether the answer was saved.
  def deliver_result_broadcast
    return unless saved_change_to_status? && (complete? || failed? || cancelled?)

    broadcast_result
  rescue StandardError => error
    Rails.error.report(error, handled: true, context: { feature: "categorize", suggestion_request_id: id })
  end

  private
    # The job's requester is this one object, so the generation and the answer share a categorizer.
    def categorizer
      @categorizer ||= Family::AutoCategorizer.new(
        family, transaction_ids: Family::CategorySuggestionReview.new(family, user:).next_batch_transaction_ids
      )
    end
end
