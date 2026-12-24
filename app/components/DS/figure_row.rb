class DS::FigureRow < DesignSystemComponent
  # One line of a breakdown list, inside a <ul>: what it is on the left, with an
  # optional hint under it, and its figure on the right, with an optional second
  # figure under that. The holding drawer's fund holdings and the portfolio's
  # actual exposure list their rows with it.
  #
  #   <%= render DS::FigureRow.new(label: "Apple", hint: t(".held.direct"),
  #         value: format_money(row.amount), value_hint: "21.47%", class: "px-4") %>
  #
  # Both figures are blurred in privacy mode. `public_value: true` leaves the
  # main one readable, for a figure that says nothing about the user, such as a
  # fund's published weight.
  #
  # For a label and one value in a <dl>, use DS::DetailRow; for columns of
  # figures under headings, DS::Table.
  attr_reader :label, :value, :hint, :value_hint, :muted, :public_value, :opts

  # @param label [String] what the row is, clipped to one line
  # @param value [String] the formatted figure
  # @param hint [String, nil] secondary line under the label
  # @param value_hint [String, nil] secondary figure under the value
  # @param muted [Boolean] secondary label colour, for a row that stands for a
  #   remainder rather than a named item
  # @param public_value [Boolean] keep the value readable in privacy mode
  # @param opts [Hash] forwarded to the <li>; :class merges with the base
  #   classes and sets the horizontal padding
  def initialize(label:, value:, hint: nil, value_hint: nil, muted: false, public_value: false, **opts)
    @label = label
    @value = value
    @hint = hint
    @value_hint = value_hint
    @muted = muted
    @public_value = public_value
    @opts = opts
  end

  # @return [String] classes for the row, merging any class the caller passed
  def container_classes
    class_names("flex items-center justify-between gap-4 py-2 border-t border-divider first:border-t-0", opts[:class])
  end

  # @return [Hash] attributes forwarded to the row element, minus the merged :class
  def container_opts
    opts.except(:class)
  end

  # @return [String] classes for the label
  def label_classes
    class_names(muted ? "text-secondary" : "text-primary", "truncate")
  end

  # @return [String] classes for the main figure
  def value_classes
    class_names("text-primary", "privacy-sensitive": !public_value)
  end
end
