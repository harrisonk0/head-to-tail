const terminal = new Terminal({ cursorBlink: true, fontSize: 14, theme: { background: "#12171a" } });
const fit = new FitAddon.FitAddon();
terminal.loadAddon(fit);
terminal.open(document.getElementById("terminal"));
terminal.onData(data => window.webkit.messageHandlers.input.postMessage(data));
terminal.onResize(({ cols, rows }) => window.webkit.messageHandlers.resize.postMessage([cols, rows]));
function appendBase64(data) {
    terminal.write(Uint8Array.from(atob(data), byte => byte.charCodeAt(0)));
}
const resize = () => {
    fit.fit();
    window.webkit.messageHandlers.resize.postMessage([terminal.cols, terminal.rows]);
};
new ResizeObserver(resize).observe(document.body);
resize();
terminal.focus();
