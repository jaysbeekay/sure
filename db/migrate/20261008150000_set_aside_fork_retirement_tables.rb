# Fork-only. A database that ran this fork's own retirement migrations
# (20260928090100, 20260928120000, 20260928140000) already has the three
# retirement tables, and upstream's 20261008150100..150300 create them again.
# Their contents are set aside under fork_* names so upstream's migrations run
# as written; RestoreForkRetirementPlans copies them back once the upstream
# schema is in place. A fresh database has none of the tables and this does
# nothing.
class SetAsideForkRetirementTables < ActiveRecord::Migration[8.1]
  TABLES = %w[retirement_plan_accounts retirement_plan_streams retirement_plans].freeze

  def up
    return unless table_exists?(:retirement_plans)

    # Index names are schema-wide in PostgreSQL. rename_table renames the
    # default-named ones and the primary key; this one is named by hand.
    if index_name_exists?(:retirement_plan_accounts, "idx_retirement_plan_accounts_unique")
      rename_index :retirement_plan_accounts, "idx_retirement_plan_accounts_unique", "idx_fork_retirement_plan_accounts_unique"
    end

    TABLES.each do |table|
      rename_table table, "fork_#{table}" if table_exists?(table)
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
