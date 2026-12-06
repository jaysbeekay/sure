class CreateFamilyCategorySuggestionRequests < ActiveRecord::Migration[8.1]
  def change
    create_table :family_category_suggestion_requests, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.string :status, default: "pending", null: false
      # [[transaction_id, category_id], ...], added to as each step of the job answers.
      t.jsonb :pairs
      # The transactions the job has sent, so the review can count what is left.
      t.jsonb :asked_transaction_ids
      t.string :error
      t.timestamps
    end

    # Two Suggest clicks can race the lookup-and-insert; this keeps a person to
    # one pending request whatever path inserts it.
    add_index :family_category_suggestion_requests, [ :family_id, :user_id ],
              unique: true, where: "status = 'pending'", name: "idx_category_suggestion_requests_pending"
  end
end
