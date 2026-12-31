import { Controller } from "@hotwired/stimulus";

// Connects to data-controller="deferred-section"
//
// Wraps a lazy frame. A morph refresh would put the placeholder back over a
// loaded section, so the frame is left out of it and loads again afterwards,
// from the address the refreshed page gave. A load that fails shows the error
// template, whose button calls load.
export default class extends Controller {
  static targets = ["frame", "error"];
  static values = { src: String };

  connect() {
    document.addEventListener("turbo:morph", this.#refresh);
  }

  disconnect() {
    document.removeEventListener("turbo:morph", this.#refresh);
  }

  keepFrame(event) {
    if (event.target === this.frameTarget && event.detail.newElement) {
      event.preventDefault();
    }
  }

  // Also an empty error response, for which Turbo sends no turbo:frame-missing.
  checkResponse(event) {
    if (!event.detail.fetchResponse.succeeded) this.rejectResponse(event);
  }

  rejectResponse(event) {
    event.preventDefault();
    this.showError();
  }

  showError() {
    this.frameTarget.replaceChildren(
      this.errorTarget.content.cloneNode(true),
    );
  }

  // Not the frame's reload(): that does nothing until a lazy frame's first load
  // has finished, and asks for wherever the last one was redirected. Eager, and
  // set while there is no address, makes setting the address the only load.
  load() {
    this.frameTarget.removeAttribute("src");
    this.frameTarget.setAttribute("loading", "eager");
    this.frameTarget.setAttribute("src", this.srcValue);
  }

  #refresh = () => {
    const unseen =
      this.frameTarget.getAttribute("loading") === "lazy" &&
      !this.frameTarget.hasAttribute("busy") &&
      !this.frameTarget.hasAttribute("complete");

    if (unseen) this.frameTarget.setAttribute("src", this.srcValue);
    else this.load();
  };
}
