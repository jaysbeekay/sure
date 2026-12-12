require "test_helper"

# The full planner page and its streams (#127, 8.2).
class RetirementPlans::PlannerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @other = users(:family_member)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: [ @user, @other ]).delete_all
    sign_in @user
    ensure_tailwind_build
  end

  test "a user without preview access is turned away from the planner and its streams" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get retirement_plan_url
    assert_redirected_to root_path

    post retirement_plan_streams_url, params: { retirement_plan_stream: { kind: "expense", name: "x", annual_amount: 1 } }
    assert_redirected_to root_path
  end

  test "without a birth year the planner asks for one instead of showing a table" do
    RetirementPlan.create!(user: @user, retirement_date: Date.current.next_year(10))

    get retirement_plan_url

    assert_response :success
    assert_select "[data-planner-needs='birth_year']"
    assert_select "#retirement-planner-table", count: 0
  end

  test "a traditional plan shows a row for every year to the end age, and whether the money lasts" do
    RetirementPlan.create!(user: @user, birth_year: 1980, end_age: 90, retirement_date: Date.new(2045, 1, 1))

    get retirement_plan_url

    assert_select "#retirement-planner-table tbody tr", count: 2070 - Date.current.year + 1
    assert_select "#retirement-planner-table tbody tr[data-year='2045'][data-retired]"
    assert_select "[data-planner-outcome]"
    # The multi-line chart draws no tooltip, so the legend is what tells the
    # nominal line from the one in today's money.
    assert_select "[data-planner-chart-line]", count: 2
  end

  test "a FIRE plan shows the earliest year on expected returns" do
    IncomeStatement.any_instance.stubs(:median_expense).returns(BigDecimal("0"))
    RetirementPlan.create!(user: @user, birth_year: 1980, mode: "fire")

    get retirement_plan_url

    assert_select "[data-planner-outcome='fire'][data-retirement-year='#{Date.current.year}']"
  end

  # With no years to plan there is nothing to project: no table, no outcome
  # and no Monte Carlo run, rather than a negative retirement age or a plan
  # that "lasts" without withdrawing anything.
  test "a plan with no years to plan, or retiring after its end age, shows nothing to project" do
    plan = RetirementPlan.create!(user: @user, birth_year: Date.current.year + 1, mode: "fire")
    RetirementPlan.any_instance.expects(:enqueue_monte_carlo).never

    get retirement_plan_url
    assert_response :success
    assert_select "[data-planner-needs='horizon']"
    assert_select "[data-planner-outcome]", count: 0
    assert_select "#retirement-planner-table", count: 0

    plan.update!(mode: "traditional", birth_year: 1980, end_age: 85, retirement_date: Date.new(2066, 1, 1))

    get retirement_plan_url
    assert_response :success
    assert_select "[data-planner-needs='horizon']"
    assert_select "#retirement-planner-table", count: 0
  end

  test "opening the planner seeds nothing and writes nothing" do
    RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(2045, 1, 1))

    assert_no_difference [ "RetirementPlan::Stream.count" ] do
      get retirement_plan_url
    end
    assert_nil RetirementPlan.find_by!(user: @user).streams_seeded_on
  end

  test "saving the planner settings stores them in their units and seeds the streams once" do
    account = @user.family.accounts.create!(owner: @user, accountable: Depository.new, name: "Seed checking", currency: "USD", balance: 1)
    create_transaction(account: account, date: Date.current.beginning_of_month - 1.month, amount: 2_000)

    patch retirement_plan_url, params: { retirement_plan: {
      birth_year: "1980", end_age: "85", inflation_rate_percent: "2.5", mode: "fire"
    } }
    plan = RetirementPlan.find_by!(user: @user)

    assert_equal [ 1980, 85, BigDecimal("0.025"), "fire" ], [ plan.birth_year, plan.end_age, plan.inflation_rate, plan.mode ]
    assert plan.streams.exists?(source: "seeded_living_costs")
    assert_no_difference "RetirementPlan::Stream.count" do
      patch retirement_plan_url, params: { retirement_plan: { end_age: "86" } }
    end
  end

  # The settings and the first seeding commit together (CodeRabbit on #251), so
  # a failure part-way leaves no plan whose streams were never seeded.
  test "a failure while seeding leaves the settings unsaved too" do
    RetirementPlan.create!(user: @user, end_age: 90)
    RetirementPlan.any_instance.stubs(:seed_living_costs).raises(RuntimeError, "seeding failed")

    assert_raises(RuntimeError) do
      patch retirement_plan_url, params: { retirement_plan: { birth_year: "1980", end_age: "85" } }
    end

    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ nil, 90, nil ], [ plan.birth_year, plan.end_age, plan.streams_seeded_on ]
  end

  test "an end age outside 50 to 120 is refused" do
    patch retirement_plan_url, params: { retirement_plan: { end_age: "30" } }

    assert_response :unprocessable_entity
  end

  # A plan already seeded skips seeding, so only the rollback stands between an
  # invalid change and a redirect.
  test "an invalid change to a seeded plan is refused and not saved" do
    RetirementPlan.create!(user: @user, end_age: 90, streams_seeded_on: Date.current)

    patch retirement_plan_url, params: { retirement_plan: { end_age: "30", birth_year: "1980" } }

    assert_response :unprocessable_entity
    assert_equal [ 90, nil ], RetirementPlan.find_by!(user: @user).then { |p| [ p.end_age, p.birth_year ] }
  end

  test "a stream is added to the signed-in user's own plan" do
    assert_difference "RetirementPlan::Stream.count", 1 do
      post retirement_plan_streams_url, params: { retirement_plan_stream: {
        kind: "income", name: "State pension", annual_amount: "11000", start_year: "2047", indexed: "1"
      } }
    end

    stream = RetirementPlan.find_by!(user: @user).streams.sole
    assert_equal [ "income", BigDecimal("11000"), 2047, "manual" ], [ stream.kind, stream.annual_amount, stream.start_year, stream.source ]
  end

  # A user with no saved plan yet: the plan the stream would belong to is not
  # created either (CodeRabbit on #251).
  test "an invalid stream is refused and nothing is written" do
    assert_not RetirementPlan.exists?(user: @user), "the user must start without a plan"

    assert_no_difference [ "RetirementPlan::Stream.count", "RetirementPlan.count" ] do
      post retirement_plan_streams_url, params: { retirement_plan_stream: { kind: "expense", name: "", annual_amount: "0" } }
    end

    assert_response :unprocessable_entity
  end

  test "another user's stream cannot be changed or deleted" do
    others = RetirementPlan.create!(user: @other).streams.create!(kind: "expense", name: "Theirs", annual_amount: 5)

    patch retirement_plan_stream_url(others), params: { retirement_plan_stream: { annual_amount: "1" } }
    assert_response :not_found
    delete retirement_plan_stream_url(others)
    assert_response :not_found

    assert_equal BigDecimal("5"), others.reload.annual_amount
  end

  test "a user's own stream can be changed and deleted" do
    stream = RetirementPlan.create!(user: @user).streams.create!(kind: "expense", name: "Mine", annual_amount: 5)

    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { annual_amount: "7" } }
    assert_equal BigDecimal("7"), stream.reload.annual_amount

    assert_difference "RetirementPlan::Stream.count", -1 do
      delete retirement_plan_stream_url(stream)
    end
  end
end
