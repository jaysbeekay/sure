class FigureRowComponentPreview < ViewComponent::Preview
  # @display container_classes max-w-[400px]
  # @param muted toggle
  # @param public_value toggle
  def default(muted: false, public_value: false)
    render DS::FigureRow.new(
      label: "Apple",
      hint: "Held directly and through funds",
      value: "$2,930.00",
      value_hint: "21.47%",
      muted: muted,
      public_value: public_value,
      class: "px-4"
    )
  end

  # @display container_classes max-w-[400px]
  def without_hints
    render DS::FigureRow.new(label: "2 more positions", value: "$860.00", muted: true, class: "px-4")
  end
end
