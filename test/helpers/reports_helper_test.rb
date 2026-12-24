require "test_helper"

class ReportsHelperTest < ActionView::TestCase
  test "realized gain methods are listed in one order whichever sale comes first" do
    expected = "Chosen lot · Average cost · First in, first out (FIFO) · Highest cost first (HIFO) · Last in, first out (LIFO)"
    methods = %w[lifo fifo chosen_lot average hifo]

    assert_equal expected, realized_gain_methods_label(methods)
    assert_equal expected, realized_gain_methods_label(methods.reverse)
    assert_equal "Average cost", realized_gain_methods_label(%w[average])
  end
end
