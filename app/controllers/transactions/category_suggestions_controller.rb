# Preview: review AI category suggestions for the uncategorised backlog.
#
# `create` starts (or reuses) the person's Family::CategorySuggestionRequest and
# renders a waiting frame; the job's broadcast points it at `show`, which renders
# the stored answer into a form with a fresh authenticity token. `destroy` stops
# a pending request. `accept` receives the rows back and applies the ones posted.
# See Family::CategorySuggestionReview for the rules.
class Transactions::CategorySuggestionsController < ApplicationController
  before_action :require_preview_features!
  before_action :set_review
  before_action :set_breadcrumbs
  before_action :set_suggestion_request, only: %i[show destroy]

  # A pending request shows its waiting frame. Otherwise the newest finished answer shows while it
  # still has a row to review and AI is available; an older answer never comes back.
  def index
    load_overview
    @suggestion_request = own_requests.pending.order(:created_at).last || unreviewed_answer
    render_answer if @suggestion_request&.complete?
  end

  def create
    load_overview

    unless @provider_configured
      render :index, status: :unprocessable_entity
      return
    end

    # The click that lost a race gets the winner's row, which may already hold the answer.
    @suggestion_request = @review.suggest
    return render_answer if unreviewed?(@suggestion_request)

    render :index
  end

  def show
    respond_to do |format|
      # The waiting frame probes status so it can navigate only once the answer is
      # final; it never reads the stored answer from this response.
      format.json { render json: { status: @suggestion_request.status } }
      format.html { render_result }
    end
  end

  # A finished request has no Stop button, but a stale one just reloads show.
  def destroy
    if @suggestion_request.cancel!
      render_result
    else
      redirect_to @suggestion_request.location, status: :see_other
    end
  end

  # A stored answer is only applied while the family still allows AI categorisation.
  def accept
    unless @review.provider_configured?
      redirect_to transactions_category_suggestions_path, alert: t(".unavailable")
      return
    end

    result = @review.accept(posted_rows)

    flash[:notice] = t(".applied", count: result.applied) if result.applied.positive?
    flash[:alert] = t(".skipped", count: result.skipped) if result.skipped.positive?
    flash[:alert] = t(".none_selected") if result.applied.zero? && result.skipped.zero?

    redirect_to transactions_category_suggestions_path
  end

  private
    def set_review
      @review = Family::CategorySuggestionReview.new(Current.family, user: Current.user)
    end

    def set_breadcrumbs
      @breadcrumbs = [
        [ t("breadcrumbs.home"), root_path ],
        [ t("breadcrumbs.transactions"), transactions_path ],
        [ t("breadcrumbs.category_suggestions"), nil ]
      ]
    end

    # Only the requester's own: another member's answer can carry accounts this person may not annotate.
    def set_suggestion_request
      @suggestion_request = Family::CategorySuggestionRequest.where(family: Current.family, user: Current.user).find(params[:id])
    end

    def own_requests
      Family::CategorySuggestionRequest.where(family: Current.family, user: Current.user)
    end

    # A newer answer supersedes older ones, even once its own rows are dealt with.
    def unreviewed_answer
      return unless @provider_configured

      request = own_requests.complete.order(:created_at).last
      request if unreviewed?(request)
    end

    # Finished, with a row still in the person's backlog: accepting or categorising every row ends it.
    def unreviewed?(request)
      request&.complete? && batch_for(request).pairs.present?
    end

    def batch_for(request)
      (@batches ||= {})[request.id] ||= @review.batch(request)
    end

    def render_result
      load_overview
      render_answer
    end

    # Expects load_overview to have run. Without AI the stored rows can't be accepted, so they aren't listed.
    def render_answer
      @batch = batch_for(@suggestion_request) if @suggestion_request.complete? && @provider_configured
      @failure_message = failure_message if @suggestion_request.failed?
      render :show
    end

    # A router reason reads as its availability message; anything else is the fixed text.
    def failure_message
      reason = @suggestion_request.error.to_s
      if I18n.exists?("ai.availability.#{reason}.member", :en)
        Ai::Availability.unavailable(:categorize, reason).message_for(Current.user)
      else
        t("transactions.category_suggestions.suggestions.failed")
      end
    end

    def load_overview
      @provider_configured = @review.provider_configured?
      @backlog_count = @review.backlog_count
      @batch_size = [ @backlog_count, Family::AutoCategorizer::SUGGEST_LIMIT ].min

      if @provider_configured && @batch_size.positive?
        @selected_model, @estimated_cost = Current.family.auto_categorize_estimate(transaction_count: @batch_size)
      end
    end

    # The rows come back from the form exactly as `show` rendered them.
    # Anything that is not a hash of rows is treated as nothing posted.
    def posted_rows
      raw = params[:suggestions]
      return [] unless raw.respond_to?(:values)

      rows = raw.values.filter_map do |row|
        row.permit(:transaction_id, :category_id, :token).to_h if row.respond_to?(:permit)
      end

      # A per-row Accept button names its row; Accept all names none.
      only = params[:only].to_s
      only.present? ? rows.select { |row| row[:transaction_id] == only } : rows
    end
end
