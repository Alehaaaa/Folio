// The promise bridge Folio's SourceRuntime uses (Core/Extensions.swift): a
// native function hands JavaScript a promise, settles it later from the
// extension's serial queue, and an async source function's own `await`s
// continue there. Checks that JavaScriptCore runs those continuations when the
// queue resolves the promise, that Promise.all overlaps the waits, and that
// rejections reach the source's try/catch.
import Foundation
import JavaScriptCore

let queue = DispatchQueue(label: "folio.check.extension")
var context: JSContext!
var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "PASS " : "FAIL ") + what)
    if !ok { failures += 1 }
}

queue.sync {
    context = JSContext(virtualMachine: JSVirtualMachine())!
    let folio = JSValue(newObjectIn: context)!
    // Like folio.fetchTextAsync: answers after `delay` seconds, off the queue.
    let fetchTextAsync: @convention(block) (String) -> JSValue? = { url in
        let ctx = JSContext.current()!
        return JSValue(newPromiseIn: ctx) { resolve, reject in
            let delay = url.contains("slow") ? 0.4 : 0.2
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                queue.async {
                    if url.contains("fail") {
                        reject?.call(withArguments: [JSValue(newErrorFromMessage: "server answered 403", in: ctx) as Any])
                    } else {
                        resolve?.call(withArguments: ["page:" + url])
                    }
                }
            }
        }
    }
    folio.setObject(fetchTextAsync, forKeyedSubscript: "fetchTextAsync" as NSString)
    context.setObject(folio, forKeyedSubscript: "folio" as NSString)
    context.evaluateScript("""
    var source = {
      search: async function (q) {
        var first = await folio.fetchTextAsync("a/" + q);
        var both = await Promise.all([folio.fetchTextAsync("slow/1"), folio.fetchTextAsync("slow/2")]);
        var caught = "";
        try { await folio.fetchTextAsync("fail"); } catch (e) { caught = e.message; }
        return [first, both[0], both[1], caught];
      }
    };
    """)
}

func invoke(_ name: String, _ arg: String) async throws -> Any? {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Any?, Error>) in
        queue.async {
            let r = context.evaluateScript("source.\(name)(\(arg))")!
            let then = r.objectForKeyedSubscript("then")!
            guard then.isInstance(of: context.objectForKeyedSubscript("Function")) else {
                cont.resume(returning: r.toObject()); return
            }
            let ok: @convention(block) (JSValue?) -> Void = { cont.resume(returning: $0?.toObject()) }
            let no: @convention(block) (JSValue?) -> Void = { _ in cont.resume(throwing: NSError(domain: "js", code: 1)) }
            r.invokeMethod("then", withArguments: [JSValue(object: ok, in: context) as Any, JSValue(object: no, in: context) as Any])
        }
    }
}

let done = DispatchSemaphore(value: 0)
Task {
    let start = Date()
    do {
        let value = try await invoke("search", "\"x\"") as? [String] ?? []
        let seconds = Date().timeIntervalSince(start)
        check(value.first == "page:a/x", "await continues after the queue resolves the promise")
        check(value.count == 4 && value[1] == "page:slow/1" && value[2] == "page:slow/2", "Promise.all gives both pages in order")
        check(value.last == "server answered 403", "a rejection reaches the source's catch with its reason")
        check(seconds < 1.15, "Promise.all overlaps the waits (\(String(format: "%.2f", seconds)) s, sequential would be 1.2 s)")
    } catch {
        check(false, "search threw \(error)")
    }
    done.signal()
}
if done.wait(timeout: .now() + 10) == .timedOut { check(false, "search never settled") }
exit(failures == 0 ? 0 : 1)
