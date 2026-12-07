// On a phone, hand the release link to the share sheet (AirDrop, Messages, Mail).
// Without the Web Share API the button stays a plain mailto: link.
const send = document.querySelector(".send");
if (send && navigator.share) {
  send.addEventListener("click", async (event) => {
    event.preventDefault();
    try {
      await navigator.share({
        title: "BridgeVM v0.1.1 for Mac",
        text: "Download BridgeVM v0.1.1 on your Mac (Apple silicon, macOS 15 or later).",
        url: "https://github.com/Ketchio-dev/bridgevm/releases/tag/v0.1.1",
      });
    } catch (error) {
      if (error.name !== "AbortError") location.href = send.href;
    }
  });
}
