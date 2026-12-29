require "test_helper"

# The approve-per-row screen. The one rule it has to hold is that a proposal is
# only ever approved by the family it was made for: the security row is shared,
# so approving publishes the classification to everyone holding the instrument.
class SecurityClassificationProposalsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @security = securities(:aapl)
    @family = users(:family_admin).family
    @proposal = Security::ClassificationProposal.propose!(
      security: @security, family: @family,
      asset_class: "equity", asset_sub_class: "stock", sector: "Technology",
      rationale: "Listed common stock on XNAS."
    )
  end

  test "the screen lists this family's pending proposals" do
    get security_classification_proposals_path

    assert_response :success
    assert_select "[data-proposal-id=?]", @proposal.id, { count: 1 }
    assert_includes response.body, "Technology"
  end

  test "an approved proposal is no longer listed" do
    @proposal.approve!(revision: @proposal.revision)

    get security_classification_proposals_path

    assert_select "[data-proposal-id=?]", @proposal.id, { count: 0 },
                  "an approved proposal is still queued for review"
  end

  test "approving from the screen classifies the security as ai" do
    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    @security.reload
    assert_equal "equity", @security.asset_class
    assert_equal "ai", @security.classification_source
    assert @proposal.reload.approved?
  end

  # The other half of the double guard, and the half no controller test drove.
  # `approve!` returns false when the security was answered by hand, or locked,
  # between the proposal being made and this click -- the window the veto exists
  # for -- and the action's `else` branch is what tells the user so. Without
  # this, that branch was reachable only through the model (raised by cubic on
  # #199).
  test "approving a proposal a person has since answered by hand reports that it was superseded" do
    @security.update!(asset_class: "fixed_income", classification_source: "manual")

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    @security.reload
    assert_equal "fixed_income", @security.asset_class,
                 "the proposal overwrote an answer a person had just given"
    assert_equal "manual", @security.classification_source
    assert @proposal.reload.pending?, "a vetoed proposal was marked approved"
    assert_equal I18n.t("security_classification_proposals.approve.superseded", ticker: @security.ticker),
                 flash[:alert]
    assert_nil flash[:notice], "a vetoed approval still reported success"
  end

  # The guard in `reject!` is correct -- the proposal stays approved and the
  # security stays classified -- but the controller ignored its return value, so
  # a stale reject from a second tab still reported success. A flash that says
  # "dismissed" about a proposal still in force is worse than no flash.
  test "rejecting an already-approved proposal reports that it was superseded" do
    @proposal.approve!(revision: @proposal.revision)

    post reject_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert @proposal.reload.approved?
    assert_equal "ai", @security.reload.classification_source
    assert_equal I18n.t("security_classification_proposals.reject.superseded", ticker: @security.ticker),
                 flash[:alert]
    assert_nil flash[:notice], "a refused rejection still reported success"
  end

  test "rejecting from the screen leaves the security alone" do
    post reject_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_nil @security.reload.asset_class
    assert @proposal.reload.rejected?
  end

  # The scoping test. Another family's proposal must not be reachable at all --
  # approving it would write the shared security row on their behalf.
  # The screen had NO role gate: `set_proposal` and nothing else. Approving
  # writes the globally shared `securities` row, so a read-only member of one
  # household could classify an instrument for every household holding it --
  # the same write the holding drawer puts behind a write-permission check two
  # clicks away (raised by the 2026-09-22 sweep, reproduced there).
  test "a guest cannot approve, and the security is untouched" do
    guest = users(:family_member)
    guest.update!(role: :guest)
    sign_in guest

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    @security.reload
    assert_nil @security.asset_class, "a guest classified a security every household shares"
    assert_nil @security.classification_source
    assert @proposal.reload.pending?, "a guest's approval was recorded"
  end

  test "a guest cannot reject either" do
    guest = users(:family_member)
    guest.update!(role: :guest)
    sign_in guest

    post reject_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert @proposal.reload.pending?, "a guest dismissed the household's proposal"
  end

  # The positive half: the gate must admit someone who may write to a position
  # they can see the security in, or it has simply broken the screen.
  test "a member who may write to a holding of the security can approve" do
    member = users(:family_member)
    member.update!(role: :member)
    accounts(:investment).update!(owner: member)
    sign_in member

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_equal "equity", @security.reload.asset_class,
                 "the gate refused someone who may write to a holding of this security"
    assert @proposal.reload.approved?
  end

  # Family scope is not the same as visibility. `accessible_accounts` excludes
  # another member's PRIVATE accounts, so a reader could be shown the ticker,
  # name and rationale for a position they are not allowed to open. Asserts
  # both sides: the viewer's own proposal still lists, the private one does not
  # (CodeRabbit, #199).
  test "a proposal for a security held only in another member's account is not listed" do
    other = users(:family_member)
    private_account = @family.accounts.create!(
      name: "Their broker", balance: 1000, currency: "USD",
      accountable: Investment.new, owner: other
    )
    hidden_security = Security.create!(
      ticker: "HIDDEN", exchange_operating_mic: "XNAS", country_code: "US"
    )
    Holding.create!(
      account: private_account, security: hidden_security, date: Date.current,
      qty: 1, price: 10, amount: 10, currency: "USD"
    )
    hidden = Security::ClassificationProposal.propose!(
      security: hidden_security, family: @family, asset_class: "equity"
    )

    get security_classification_proposals_path

    assert_select "[data-proposal-id=?]", @proposal.id, { count: 1 },
                  "the viewer's own proposal stopped being listed"
    assert_select "[data-proposal-id=?]", hidden.id, { count: 0 },
                  "a proposal for a holding in another member's account was listed"
  end

  # `classification_source` says who set the ASSET classification, and
  # `classification_attributes_from` writes the asset columns only while the
  # source is nil or "default". Stamping "ai" for a proposal that answered only
  # a region would shut the provider out of those columns permanently
  # (CodeRabbit, #199).
  test "a region-only approval does not claim the classification as ai" do
    region_only = Security::ClassificationProposal.propose!(
      security: @security, family: @family,
      asset_class: nil, asset_sub_class: nil, sector: nil, region: "north_america"
    )

    post approve_security_classification_proposal_path(region_only), params: { revision: region_only.revision }

    @security.reload
    assert_equal "north_america", @security.region, "the region the proposal answered was not written"
    assert_nil @security.classification_source,
               "a region-only approval claimed the classification and locked the provider out"
    assert_nil @security.asset_class
  end

  # The other side of the same rule, so the fix cannot be "never stamp ai".
  test "an approval that answers the asset class does claim it as ai" do
    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    @security.reload
    assert_equal "equity", @security.asset_class
    assert_equal "ai", @security.classification_source
  end

  # `approve!` returns false for three different reasons and the screen used to
  # report the same "classified by hand" message for all of them, including for
  # a proposal this user had already approved in another tab.
  test "approving an already-approved proposal says so rather than blaming a hand edit" do
    @proposal.approve!(revision: @proposal.revision)

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_equal I18n.t("security_classification_proposals.approve.already_approved",
                        ticker: @security.ticker), flash[:alert]
  end

  test "approving a dismissed proposal says it was dismissed" do
    @proposal.reject!(revision: @proposal.revision)

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_equal I18n.t("security_classification_proposals.approve.already_rejected",
                        ticker: @security.ticker), flash[:alert]
  end

  # Dismissing twice leaves the proposal in exactly the state asked for, so
  # reporting a failure would tell the user their own action did not happen.
  test "dismissing twice reports the dismissal rather than a failure" do
    @proposal.reject!(revision: @proposal.revision)

    post reject_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_equal I18n.t("security_classification_proposals.reject.success",
                        ticker: @security.ticker), flash[:notice]
    assert_nil flash[:alert]
  end

  # A lock is the user's standing veto over every source. Telling them the
  # security was "classified by hand" sends them looking for an edit that never
  # happened (CodeRabbit, #199).
  test "approving a locked security says it is locked, not that it was hand-edited" do
    @security.update!(classification_locked: true)

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_equal I18n.t("security_classification_proposals.approve.locked",
                        ticker: @security.ticker), flash[:alert]
    assert @proposal.reload.pending?, "a refused approval was recorded anyway"
  end

  # The other half of the same branch: an unlocked security that someone
  # classified by hand still reports the hand edit.
  test "approving a hand-classified security still says it was classified by hand" do
    @security.update!(classification_source: "manual")

    post approve_security_classification_proposal_path(@proposal), params: { revision: @proposal.revision }

    assert_equal I18n.t("security_classification_proposals.approve.superseded",
                        ticker: @security.ticker), flash[:alert]
  end

  test "another family's proposal cannot be approved" do
    other_family = users(:josh).family
    other_security = Security.create!(ticker: "MSFT2", exchange_operating_mic: "XNAS", country_code: "US")
    theirs = Security::ClassificationProposal.propose!(
      security: other_security, family: other_family, asset_class: "equity"
    )

    post approve_security_classification_proposal_path(theirs), params: { revision: theirs.revision }

    assert_response :not_found
    assert_nil other_security.reload.asset_class
    assert theirs.reload.pending?
  end

  test "another family's proposals are not listed" do
    other_family = users(:josh).family
    other_security = Security.create!(ticker: "MSFT3", exchange_operating_mic: "XNAS", country_code: "US")
    theirs = Security::ClassificationProposal.propose!(
      security: other_security, family: other_family, asset_class: "equity"
    )

    get security_classification_proposals_path

    assert_select "[data-proposal-id=?]", theirs.id, { count: 0 },
                  "another family's proposal was listed"
  end

  # `propose!` replaces a pending answer in place. Each row's buttons carry the
  # revision the person read, so a decision on it can be checked against the
  # answer still on the row.
  test "the screen posts the revision of the answer it shows" do
    get security_classification_proposals_path

    [ approve_security_classification_proposal_path(@proposal),
      reject_security_classification_proposal_path(@proposal) ].each do |action|
      assert_select "form[action=?] input[type=hidden][name=revision][value=?]", action, @proposal.revision,
                    { count: 1 }, "#{action} does not post the revision the person read"
    end
  end

  test "approving an answer replaced since the screen was read is refused and says it changed" do
    read = @proposal.revision
    Security::ClassificationProposal.propose!(
      security: @security, family: @family, asset_class: "fixed_income", asset_sub_class: "bond"
    )

    post approve_security_classification_proposal_path(@proposal), params: { revision: read }

    assert_nil @security.reload.asset_class, "an answer the person never read was written"
    assert @proposal.reload.pending?
    assert_equal I18n.t("security_classification_proposals.approve.changed", ticker: @security.ticker),
                 flash[:alert]
    assert_nil flash[:notice]
  end

  test "rejecting an answer replaced since the screen was read is refused and says it changed" do
    read = @proposal.revision
    Security::ClassificationProposal.propose!(
      security: @security, family: @family, asset_class: "fixed_income", asset_sub_class: "bond"
    )

    post reject_security_classification_proposal_path(@proposal), params: { revision: read }

    assert @proposal.reload.pending?, "an answer the person never read was dismissed"
    assert_equal I18n.t("security_classification_proposals.reject.changed", ticker: @security.ticker),
                 flash[:alert]
    assert_nil flash[:notice]
  end

  # A form from before revisions were posted, or a hand-made request, carries
  # none. Nothing changed on the row, so "changed since you opened it" would be
  # wrong; the page is what was out of date.
  [ nil, "" ].each do |revision|
    test "approving with #{revision.inspect} for a revision is refused and says the page was out of date" do
      post approve_security_classification_proposal_path(@proposal), params: { revision: revision }.compact

      assert_nil @security.reload.asset_class
      assert @proposal.reload.pending?
      assert_equal I18n.t("security_classification_proposals.approve.out_of_date", ticker: @security.ticker),
                   flash[:alert]
    end

    test "rejecting with #{revision.inspect} for a revision is refused and says the page was out of date" do
      post reject_security_classification_proposal_path(@proposal), params: { revision: revision }.compact

      assert @proposal.reload.pending?
      assert_equal I18n.t("security_classification_proposals.reject.out_of_date", ticker: @security.ticker),
                   flash[:alert]
    end
  end
end
