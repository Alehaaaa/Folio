// Folio gives sources promise versions of its requests and browser
// (folio.fetchTextAsync, folio.browserAsync.open, ...). The checks fake the
// synchronous ones; this adds the promise versions on top of whatever fakes a
// check sets up, looked up at call time so later reassignments still apply.
// Requiring it patches node:vm so every context with a `folio` gets them.
const vm = require("node:vm");

const NAMES = ["fetchText", "fetchJSON", "fetchWith", "fetchFirst", "hardcover"];

function asyncFolio(folio) {
  if (!folio || folio.__asyncFolio) return folio;
  Object.defineProperty(folio, "__asyncFolio", { value: true });
  for (const name of NAMES) {
    if (Object.getOwnPropertyDescriptor(folio, name + "Async")) continue;
    Object.defineProperty(folio, name + "Async", {
      configurable: true,
      get() {
        return typeof folio[name] === "function" ? async (...args) => folio[name](...args) : undefined;
      }
    });
  }
  if (!Object.getOwnPropertyDescriptor(folio, "browserAsync")) {
    Object.defineProperty(folio, "browserAsync", {
      configurable: true,
      get() {
        const browser = folio.browser;
        if (!browser) return undefined;
        const out = {};
        for (const key of Object.keys(browser)) {
          if (typeof browser[key] === "function") out[key] = async (...args) => browser[key](...args);
        }
        return out;
      }
    });
  }
  return folio;
}

const createContext = vm.createContext;
vm.createContext = function (context, ...rest) {
  if (context && context.folio) asyncFolio(context.folio);
  return createContext.call(vm, context, ...rest);
};
const runInNewContext = vm.runInNewContext;
vm.runInNewContext = function (code, context, ...rest) {
  if (context && context.folio) asyncFolio(context.folio);
  return runInNewContext.call(vm, code, context, ...rest);
};
const runInContext = vm.runInContext;
vm.runInContext = function (code, context, ...rest) {
  if (context && context.folio) asyncFolio(context.folio);
  return runInContext.call(vm, code, context, ...rest);
};

module.exports = asyncFolio;
