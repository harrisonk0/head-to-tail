async function startDesktop(username, password) {
    const status = document.getElementById("status");
    const stream = new URL("stream", location.href);
    stream.protocol = "ws:";
    await import("./novnc.js");
    const display = new LiteRFB(document.getElementById("screen"), stream.href, {
        credentials: { username, password },
    });
    display.scaleViewport = true;
    display.addEventListener("connect", () => { status.textContent = ""; });
    display.addEventListener("disconnect", ({ detail }) => {
        status.textContent = detail.clean ? "Disconnected" : "VNC connection closed";
    });
    display.addEventListener("securityfailure", () => { status.textContent = "VNC authentication failed"; });
    display.addEventListener("credentialsrequired", () => {
        status.textContent = "The server needs different VNC credentials";
    });
}
