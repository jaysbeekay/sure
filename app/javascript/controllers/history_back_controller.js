import { Controller } from "@hotwired/stimulus";

// Navigates back in browser history. A strict script-src CSP blocks
// `javascript:` URLs (they're treated as inline script, same as
// onclick="..."), so this replaces any `href="javascript:history.back()"`.
//
// On a link, the href is the way back when this tab has no earlier page of
// the app to return to, such as a cold open from a notification or a shared
// link: the click then follows the link. Turbo numbers the history entries it
// makes, so an index above 0 means an app page sits behind this one.
export default class extends Controller {
  back(event) {
    if (this.element.href && !this.#hasAppHistory()) return;

    event.preventDefault();
    window.history.back();
  }

  #hasAppHistory() {
    return (window.history.state?.turbo?.restorationIndex ?? 0) > 0;
  }
}
