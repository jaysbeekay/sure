require "test_helper"

# Rows are read from the file by the configuration step. Changing the file or
# the settings afterwards must not leave them publishable.
class Import::StaleRowsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  FIRST_FILE = "date,amount,name,category\n2024-05-15,-42.50,Grocery,Food\n"
  SECOND_FILE = "date,amount,name,category\n2024-06-01,-7.00,Bakery,Bread\n2024-06-02,-3.00,Kiosk,Bread\n"

  setup do
    sign_in @user = users(:family_admin)
    @family = @user.family
    @account = accounts(:depository)
    @template = @family.imports.create!(type: "TransactionImport", status: "complete", account: @account, **settings("inflows_negative"))
    @import = @family.imports.create!(type: "TransactionImport", account: @account)

    upload FIRST_FILE
    configure
  end

  test "a template applied after configuring takes the import out of publishing until it is configured again" do
    assert @import.reload.publishable?
    assert_equal 42.5, @import.rows.sole.signed_amount

    put apply_template_import_url(@import)

    assert_redirected_to import_configuration_url(@import)
    assert_not_publishable
    assert_equal "inflows_negative", @import.signage_convention

    configure "inflows_negative"
    assert @import.reload.publishable?
    assert_equal(-42.5, @import.rows.sole.signed_amount)
  end

  test "a second file replaces the first one's rows, mappings and count" do
    assert_equal [ "Food" ], @import.mappings.categories.pluck(:key)

    upload SECOND_FILE

    assert_redirected_to import_configuration_url(@import, template_hint: true)
    assert_not_publishable

    configure
    perform_enqueued_jobs(only: ImportJob) { post publish_import_url(@import) }

    @import.reload
    assert_equal 2, @import.rows_count
    assert_equal [ "Bread" ], @import.mappings.categories.pluck(:key)
    assert_equal %w[Bakery Kiosk], @import.entries.pluck(:name).sort
  end

  test "a failed import takes a new file the same way" do
    @import.update!(status: "failed")

    upload SECOND_FILE

    assert_not_publishable
  end

  test "the page of an import without rows leads back to the configuration step" do
    upload SECOND_FILE

    get import_url(@import)
    5.times { follow_redirect! if response.redirect? }

    assert_equal import_configuration_path(@import), request.path
  end

  %w[pending failed].each do |status|
    test "publishing a #{status} import from a page opened before its rows were dropped leads back to the configuration step" do
      @import.update!(status: status)
      upload SECOND_FILE

      assert_no_enqueued_jobs(only: ImportJob) { post publish_import_url(@import) }

      assert_redirected_to import_url(@import)
      5.times { follow_redirect! if response.redirect? }
      assert_response :success
      assert_equal import_configuration_path(@import), request.path
      assert_equal I18n.t("import.cleans.show.not_configured"), flash[:alert]
      assert_includes response.body, I18n.t("import.cleans.show.not_configured")
      assert_not_includes CGI.unescapeHTML(response.body), I18n.t("imports.publish.not_publishable")
      assert_equal status, @import.reload.status
    end
  end

  test "rows dropped between the page's check and the claim lead back the same way" do
    @import.update!(status: "failed")
    TransactionImport.any_instance.stubs(:publishable?).returns(true).then.returns(false)

    assert_no_enqueued_jobs(only: ImportJob) { post publish_import_url(@import) }

    assert_redirected_to import_url(@import)
    assert_equal "failed", @import.reload.status
  end

  # Its import page has no steps to lead back to, so the message has to say it.
  test "publishing a QIF import that is not ready says so" do
    ensure_tailwind_build
    qif = @family.imports.create!(type: "QifImport", raw_file_str: "!Type:Bank\nD01/15/2024\nT-10.00\nPShop\n^\n")
    qif.generate_rows_from_csv

    assert_no_enqueued_jobs(only: ImportJob) { post publish_import_url(qif) }

    assert_redirected_to import_url(qif)
    follow_redirect!
    assert_response :success
    assert_includes CGI.unescapeHTML(response.body), "This import isn't ready to publish."
    assert qif.reload.pending?
  end

  test "publishing raises any other runtime error" do
    TransactionImport.any_instance.stubs(:publish_later).raises(RuntimeError, "unexpected")

    assert_raises(RuntimeError, match: "unexpected") { post publish_import_url(@import) }
  end

  test "a file refused by the upload step leaves the rows alone" do
    assert_no_changes -> { [ @import.reload.raw_file_str, @import.rows.ids ] } do
      upload "date,amount"
      assert_response :unprocessable_entity

      patch import_upload_url(@import), params: { import: { raw_file_str: SECOND_FILE, col_sep: ",", account_id: SecureRandom.uuid } }
      assert_response :not_found
    end
  end

  test "a second file can go to another account" do
    patch import_upload_url(@import), params: { import: { raw_file_str: SECOND_FILE, col_sep: ",", account_id: accounts(:credit_card).id } }

    assert_equal accounts(:credit_card), @import.reload.account
    assert_not_publishable
  end

  test "an upload that cannot be saved leaves the rows alone" do
    TransactionImport.any_instance.stubs(:save!).raises(ActiveRecord::ConnectionFailed, "connection lost")

    assert_no_changes -> { [ @import.reload.raw_file_str, @import.rows.ids ] } do
      assert_raises(ActiveRecord::ConnectionFailed) { upload SECOND_FILE }
    end
  end

  # The job reads these rows, and a finished import's page needs them.
  %w[importing complete reverting revert_failed].each do |status|
    test "an import that is #{status} keeps its rows" do
      Import.find(@import.id).update!(status: status)

      assert_no_changes -> { [ @import.reload.rows.ids, @import.rows_count ] } do
        put apply_template_import_url(@import)
        upload SECOND_FILE
      end
    end
  end

  test "an import claimed since it was loaded keeps its rows" do
    stale = Import.find(@import.id)
    @import.update!(status: "importing")

    assert_no_difference -> { @import.rows.count } do
      stale.discard_stale_rows!
    end
  end

  test "a template that cannot be applied leaves the rows alone" do
    @template.update_columns(rows_to_skip: 50)

    assert_no_changes -> { [ @import.reload.attributes, @import.rows.ids ] } do
      assert_raises(ActiveRecord::RecordInvalid) { @import.apply_template!(@template) }
    end
  end

  test "a template applied to a Sure export drops its rows and keeps the export's settings" do
    export = @family.imports.create!(type: "TransactionImport", account: @account,
      raw_file_str: "#{Family::DataExporter::TRANSACTIONS_CSV_HEADERS.join(",")}\n2024-05-15,Checking,42.5,Grocery,,,,USD\n")
    export.generate_rows_from_csv
    @template.update!(signage_convention: "inflows_positive")

    assert_difference -> { export.rows.count }, -1 do
      export.apply_template!(@template)
    end

    assert_equal "inflows_negative", export.reload.signage_convention
  end

  test "rows read from a PDF are kept, as no configuration step can read them again" do
    pdf = @family.imports.create!(type: "PdfImport", account: @account)
    pdf.rows.create!(source_row_number: 1, date: "05/15/2024", amount: "10", currency: "USD", name: "Coffee")

    assert_no_difference -> { pdf.rows.count } do
      pdf.discard_stale_rows!
    end
  end

  private
    def upload(csv)
      patch import_upload_url(@import), params: { import: { raw_file_str: csv, col_sep: ",", account_id: @account.id } }
    end

    def configure(signage_convention = "inflows_positive")
      patch import_configuration_url(@import), params: { import: settings(signage_convention) }
    end

    def settings(signage_convention)
      { date_col_label: "date", amount_col_label: "amount", name_col_label: "name", category_col_label: "category",
        date_format: "%Y-%m-%d", signage_convention: signage_convention }
    end

    def assert_not_publishable
      @import.reload
      assert_empty @import.rows
      assert_equal 0, @import.rows_count
      assert_not @import.publishable?
      assert_raises(Import::NotPublishableError) { @import.publish_later }
      assert_no_enqueued_jobs only: ImportJob
    end
end
