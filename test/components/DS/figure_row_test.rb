require "test_helper"

class DS::FigureRowTest < ViewComponent::TestCase
  test "renders the label and hint beside the value and its hint" do
    render_inline(DS::FigureRow.new(label: "Apple", hint: "Held directly", value: "$2,930.00", value_hint: "21.47%"))

    assert_selector "li > div:first-child p.text-primary.truncate", text: "Apple"
    assert_selector "li > div:first-child p.text-xs.text-secondary", text: "Held directly"
    assert_selector "li > div:last-child p.text-primary", text: "$2,930.00"
    assert_selector "li > div:last-child p.text-xs.text-secondary", text: "21.47%"
  end

  test "both figures are privacy-sensitive unless told otherwise" do
    render_inline(DS::FigureRow.new(label: "Apple", hint: "Held directly", value: "$2,930.00", value_hint: "21.47%"))

    assert_selector "p.privacy-sensitive", count: 2
    assert_selector "p.privacy-sensitive", text: "$2,930.00"
    assert_selector "p.privacy-sensitive", text: "21.47%"
  end

  test "a public value stays readable and its hint is still privacy-sensitive" do
    render_inline(DS::FigureRow.new(label: "Apple", value: "7.00%", value_hint: "$420.00", public_value: true))

    assert_selector "p:not(.privacy-sensitive)", text: "7.00%"
    assert_selector "p.privacy-sensitive", text: "$420.00", count: 1
  end

  test "omits the hints when none are given" do
    render_inline(DS::FigureRow.new(label: "2 more positions", value: "$10.00"))

    assert_selector "p", count: 2
  end

  test "mutes the label of a row that names no single item" do
    render_inline(DS::FigureRow.new(label: "2 more positions", value: "$10.00", muted: true))

    assert_selector "p.text-secondary.truncate", text: "2 more positions"
    assert_no_selector "p.text-primary", text: "2 more positions"
  end

  test "merges the caller's class and forwards its data attributes" do
    render_inline(DS::FigureRow.new(label: "Apple", value: "$1.00", class: "px-4", data: { exposure_row: "aapl" }))

    assert_selector "li.flex.border-divider.px-4[data-exposure-row=aapl]", count: 1
  end
end
