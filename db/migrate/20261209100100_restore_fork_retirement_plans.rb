# Fork-only. Copies the plans SetAsideForkRetirementTables set aside into the
# tables upstream's migrations created, then drops the fork copies. The fork's
# streams have no `currency` or `valued_on`: an amount was entered in the
# family's currency, and the day it was last changed is the date its money is
# in, which is how upstream fills both for a new stream. Also drops the
# family_id index the fork's copy of 20260919120000 created and upstream's
# leaves out, since the unique (family_id, security_id) index serves it.
class RestoreForkRetirementPlans < ActiveRecord::Migration[8.1]
  def up
    if table_exists?(:fork_retirement_plans)
      execute <<~SQL
        INSERT INTO retirement_plans (id, user_id, safe_withdrawal_rate, expected_annual_return, savings_rate,
          retirement_date, birth_year, end_age, inflation_rate, mode, streams_seeded_on, return_volatility,
          success_target, created_at, updated_at)
        SELECT id, user_id, safe_withdrawal_rate, expected_annual_return, savings_rate,
          retirement_date, birth_year, end_age, inflation_rate, mode, streams_seeded_on, return_volatility,
          success_target, created_at, updated_at
        FROM fork_retirement_plans
      SQL

      execute <<~SQL
        INSERT INTO retirement_plan_streams (id, retirement_plan_id, kind, name, annual_amount, currency,
          start_year, end_year, indexed, valued_on, source, account_id, created_at, updated_at)
        SELECT s.id, s.retirement_plan_id, s.kind, s.name, s.annual_amount, f.currency,
          s.start_year, s.end_year, s.indexed, s.updated_at::date, s.source, s.account_id, s.created_at, s.updated_at
        FROM fork_retirement_plan_streams s
        JOIN fork_retirement_plans p ON p.id = s.retirement_plan_id
        JOIN users u ON u.id = p.user_id
        JOIN families f ON f.id = u.family_id
      SQL

      execute <<~SQL
        INSERT INTO retirement_plan_accounts (id, retirement_plan_id, account_id, created_at, updated_at)
        SELECT id, retirement_plan_id, account_id, created_at, updated_at
        FROM fork_retirement_plan_accounts
      SQL

      drop_table :fork_retirement_plan_accounts
      drop_table :fork_retirement_plan_streams
      drop_table :fork_retirement_plans
    end

    remove_index :security_classification_proposals, name: "index_security_classification_proposals_on_family_id", if_exists: true
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
