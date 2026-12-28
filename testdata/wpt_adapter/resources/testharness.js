/*
 * Minimal WPT-compatible testharness.js fallback for the Rust Browser WPT
 * adapter. Implements the subset of the testharness API used by the local
 * adapter fixtures and simple upstream WPT tests:
 *   test(), async_test(), promise_test(), setup(), teardown(),
 *   add_cleanup(), add_start_callback(), add_completion_callback(),
 *   assert_* helpers and promise_rejects_*.
 *
 * Results are exposed on window.__wpt_results (and window.__wpt_partial while
 * tests are pending) so the runner can read completion without a browser
 * automation channel. Upstream WPT checkouts serve their own testharness.js;
 * the runner only appends its completion bridge to that file.
 */
(function (global) {
  'use strict';

  var PASS = 0;
  var FAIL = 1;
  var TIMEOUT = 2;
  var NOTRUN = 3;

  var tests = [];
  var currentTest = null;
  var currentIndex = 0;
  var started = false;
  var finished = false;
  var finishedStatus = 0;
  var finishedMessage = '';
  var setupFns = [];
  var teardownFns = [];
  var startCallbacks = [];
  var completionCallbacks = [];
  var globalCleanups = [];
  var running = false;

  function formatValue(value) {
    if (value === undefined) return 'undefined';
    if (value === null) return 'null';
    if (typeof value === 'string') return '"' + value + '"';
    if (typeof value === 'number' || typeof value === 'boolean') return String(value);
    if (typeof value === 'function') return value.name ? '[Function ' + value.name + ']' : '[Function]';
    if (value instanceof Error) return value.name + ': ' + value.message;
    try {
      var seen = [];
      var text = JSON.stringify(value, function (key, v) {
        if (v && typeof v === 'object') {
          if (seen.indexOf(v) >= 0) return '[Circular]';
          seen.push(v);
        }
        return v;
      });
      return text === undefined ? String(value) : text;
    } catch (e) {
      return String(value);
    }
  }

  function AssertionError(message) {
    this.name = 'AssertionError';
    this.message = String(message === undefined ? '' : message);
    if (Error.captureStackTrace) Error.captureStackTrace(this, AssertionError);
  }
  AssertionError.prototype = Object.create(Error.prototype);
  AssertionError.prototype.constructor = AssertionError;

  function fail(message) {
    throw new AssertionError(message);
  }

  function prefix(message) {
    return message ? String(message) + ': ' : '';
  }

  function errorMessage(error) {
    if (error === undefined || error === null) return 'undefined error';
    if (error instanceof Error || (typeof error === 'object' && error.message !== undefined)) {
      var name = error.name && error.name !== 'AssertionError' ? String(error.name) + ': ' : '';
      return name + String(error.message === undefined ? '' : error.message);
    }
    return String(error);
  }

  function assert(condition, message, description) {
    if (!condition) fail(prefix(description) + message);
  }

  global.assert_true = function (actual, description) {
    assert(actual === true || Boolean(actual), 'expected true, got ' + formatValue(actual), description);
  };
  global.assert_false = function (actual, description) {
    assert(!actual, 'expected false, got ' + formatValue(actual), description);
  };
  global.assert_equals = function (actual, expected, description) {
    var same = actual === expected || (typeof actual === 'number' && typeof expected === 'number' && isNaN(actual) && isNaN(expected));
    assert(same, 'expected ' + formatValue(expected) + ' but got ' + formatValue(actual), description);
  };
  global.assert_not_equals = function (actual, expected, description) {
    var same = actual === expected || (typeof actual === 'number' && typeof expected === 'number' && isNaN(actual) && isNaN(expected));
    assert(!same, 'did not expect ' + formatValue(expected), description);
  };
  global.assert_array_equals = function (actual, expected, description) {
    if (!Array.isArray(actual) && typeof actual !== 'object') {
      fail(prefix(description) + 'expected array, got ' + formatValue(actual));
    }
    var a = Array.prototype.slice.call(actual || []);
    var e = Array.prototype.slice.call(expected || []);
    assert(a.length === e.length,
      'expected length ' + e.length + ' but got ' + a.length +
      ' (actual=' + formatValue(a) + ' expected=' + formatValue(e) + ')', description);
    for (var i = 0; i < e.length; i++) {
      if (a[i] !== e[i]) {
        fail(prefix(description) + 'expected [' + e.join(', ') + '] but got [' + a.join(', ') + '] (index ' + i + ')');
      }
    }
  };
  global.assert_object_equals = function (actual, expected, description) {
    assert(actual !== null && expected !== null && typeof actual === 'object' && typeof expected === 'object',
      'expected objects, got ' + formatValue(actual) + ' and ' + formatValue(expected), description);
    var ak = Object.keys(actual);
    var ek = Object.keys(expected);
    assert(ak.length === ek.length,
      'expected keys ' + formatValue(ek) + ' but got ' + formatValue(ak), description);
    for (var i = 0; i < ek.length; i++) {
      var k = ek[i];
      assert(Object.prototype.hasOwnProperty.call(actual, k) && actual[k] === expected[k],
        'property ' + k + ': expected ' + formatValue(expected[k]) + ' but got ' + formatValue(actual[k]), description);
    }
  };
  global.assert_less_than = function (actual, expected, description) {
    assert(actual < expected, 'expected ' + formatValue(actual) + ' to be less than ' + formatValue(expected), description);
  };
  global.assert_less_than_equal = function (actual, expected, description) {
    assert(actual <= expected, 'expected ' + formatValue(actual) + ' to be <= ' + formatValue(expected), description);
  };
  global.assert_greater_than = function (actual, expected, description) {
    assert(actual > expected, 'expected ' + formatValue(actual) + ' to be greater than ' + formatValue(expected), description);
  };
  global.assert_greater_than_equal = function (actual, expected, description) {
    assert(actual >= expected, 'expected ' + formatValue(actual) + ' to be >= ' + formatValue(expected), description);
  };
  global.assert_approx_equals = function (actual, expected, epsilon, description) {
    assert(Math.abs(actual - expected) <= epsilon,
      'expected ' + formatValue(actual) + ' to be within ' + formatValue(epsilon) + ' of ' + formatValue(expected), description);
  };
  global.assert_in_array = function (expected, actual, description) {
    assert(Array.prototype.indexOf.call(actual, expected) >= 0,
      'expected ' + formatValue(expected) + ' in ' + formatValue(actual), description);
  };
  global.assert_regexp_match = function (actual, regexp, description) {
    assert(regexp.test(actual), 'expected ' + formatValue(actual) + ' to match ' + String(regexp), description);
  };
  global.assert_exists = function (actual, description) {
    assert(actual !== null && actual !== undefined, 'expected value to exist', description);
  };
  global.assert_own_property = function (object, property, description) {
    assert(object !== null && object !== undefined && Object.prototype.hasOwnProperty.call(object, property),
      'expected own property ' + formatValue(property) + ' on ' + formatValue(object), description);
  };
  global.assert_inherits = function (object, property, description) {
    assert(object !== null && object !== undefined && property in Object(object),
      'expected inherited property ' + formatValue(property), description);
  };
  global.assert_class_string = function (object, expected, description) {
    var actual = Object.prototype.toString.call(object);
    assert(actual === expected, 'expected ' + expected + ' but got ' + actual, description);
  };
  global.assert_implements = function (object, property, description) {
    assert(object !== null && object !== undefined && typeof object[property] !== 'undefined',
      'expected implementation of ' + formatValue(property), description);
  };
  global.assert_idl_attribute = function (object, property, description) {
    assert(object !== null && object !== undefined && property in Object(object),
      'expected IDL attribute ' + formatValue(property), description);
  };
  global.assert_readonly = function (object, property, description) {
    var value = object[property];
    object[property] = '__wpt_readonly_probe__';
    assert(object[property] === value, 'expected ' + formatValue(property) + ' to be readonly', description);
    object[property] = value;
  };
  global.assert_unreached = function (description) {
    fail(prefix(description) + 'unreached');
  };

  global.assert_throws_js = function (constructor, func, description) {
    var threw = false;
    var caught = null;
    try {
      func();
    } catch (e) {
      threw = true;
      caught = e;
    }
    if (!threw) fail(prefix(description) + 'expected function to throw');
    if (constructor && !(caught instanceof constructor)) {
      fail(prefix(description) + 'expected ' + (constructor.name || 'specified constructor') +
        ' but got ' + errorMessage(caught));
    }
    return caught;
  };

  global.assert_throws_dom = function (name, func, description) {
    var threw = false;
    var caught = null;
    try {
      func();
    } catch (e) {
      threw = true;
      caught = e;
    }
    if (!threw) fail(prefix(description) + 'expected function to throw');
    if (caught && caught.name !== name) {
      fail(prefix(description) + 'expected ' + name + ' but got ' + errorMessage(caught));
    }
    return caught;
  };

  global.assert_throws = function (expected, func, description) {
    var threw = false;
    var caught = null;
    try {
      func();
    } catch (e) {
      threw = true;
      caught = e;
    }
    if (!threw) fail(prefix(description) + 'expected function to throw');
    if (typeof expected === 'string') {
      if (!caught || caught.name !== expected) {
        fail(prefix(description) + 'expected ' + expected + ' but got ' + errorMessage(caught));
      }
    } else if (typeof expected === 'function') {
      if (!(caught instanceof expected)) {
        fail(prefix(description) + 'expected ' + (expected.name || 'constructor') + ' but got ' + errorMessage(caught));
      }
    } else if (expected && typeof expected === 'object' && expected.name) {
      if (!caught || caught.name !== expected.name) {
        fail(prefix(description) + 'expected ' + expected.name + ' but got ' + errorMessage(caught));
      }
    }
    return caught;
  };

  global.format_value = formatValue;

  function Test(name, fn, kind) {
    this.name = String(name === undefined ? '' : name);
    this.fn = fn;
    this.kind = kind;
    this.status = null;
    this.message = '';
    this.subtests = [];
    this.cleanups = [];
    this.phase = 'created';
    this.startTime = null;
  }

  Test.prototype.add_cleanup = function (func) {
    if (typeof func === 'function') this.cleanups.push(func);
  };

  Test.prototype._finishWith = function (status, message) {
    if (this.phase === 'done' || this.phase === 'cleanup') return;
    this.status = status;
    this.message = message === undefined || message === null ? '' : String(message);
    this.phase = 'cleanup';
    var self = this;
    var pending = this.cleanups.slice();
    pending.push.apply(pending, globalCleanups.splice(0));
    function runNext() {
      if (!pending.length) {
        self.phase = 'done';
        publishPartial();
        advance();
        return;
      }
      var cleanup = pending.pop();
      try {
        var result = cleanup();
        if (result && typeof result.then === 'function') {
          result.then(function () { runNext(); }, function (e) {
            if (self.status === PASS) {
              self.status = FAIL;
              self.message = 'cleanup failed: ' + errorMessage(e);
            }
            runNext();
          });
          return;
        }
      } catch (e) {
        if (self.status === PASS) {
          self.status = FAIL;
          self.message = 'cleanup failed: ' + errorMessage(e);
        }
      }
      runNext();
    }
    runNext();
  };

  Test.prototype.fail = function (error) {
    if (this.phase === 'done' || this.phase === 'cleanup') return;
    this._finishWith(FAIL, errorMessage(error));
  };

  Test.prototype.done = function () {
    if (this.phase === 'done' || this.phase === 'cleanup') return;
    this._finishWith(PASS, '');
  };

  Test.prototype.step = function (func, thisObject, args) {
    if (this.phase === 'done') return undefined;
    try {
      return func.apply(thisObject, args || []);
    } catch (e) {
      this.fail(e);
      return undefined;
    }
  };

  Test.prototype.step_func = function (func) {
    var self = this;
    return function () {
      return self.step(func, this, arguments);
    };
  };

  Test.prototype.step_func_done = function (func) {
    var self = this;
    return function () {
      if (self.phase === 'done' || self.phase === 'cleanup') return undefined;
      try {
        var result = typeof func === 'function' ? func.apply(this, arguments) : undefined;
        if (result && typeof result.then === 'function') {
          result.then(function () { self.done(); }, function (e) { self.fail(e); });
        } else {
          self.done();
        }
        return result;
      } catch (e) {
        self.fail(e);
        return undefined;
      }
    };
  };

  Test.prototype.step_timeout = function (func, timeout) {
    var self = this;
    return setTimeout(function () {
      self.step(func, self, []);
    }, Number(timeout) || 0);
  };

  Test.prototype.unreached_func = function (description) {
    var self = this;
    return function () {
      self.fail(prefix(description) + 'unreached');
    };
  };

  function snapshot(full) {
    var out = [];
    for (var i = 0; i < tests.length; i++) {
      var test = tests[i];
      var status = test.status;
      var message = test.message;
      if (!full && (status === null || status === undefined)) {
        status = TIMEOUT;
        message = 'test did not complete before runner timeout';
      } else if (full && (status === null || status === undefined)) {
        status = NOTRUN;
      }
      out.push({
        name: test.name,
        status: status,
        message: message || '',
        subtests: []
      });
    }
    return out;
  }

  function publishPartial() {
    try {
      global.__wpt_partial = {
        status: 'OK',
        message: '',
        complete: false,
        tests: snapshot(false)
      };
    } catch (e) {}
  }

  function publishComplete() {
    var result = {
      status: finishedStatus === 0 ? 'OK' : (finishedStatus === 2 ? 'TIMEOUT' : 'ERROR'),
      message: finishedMessage,
      complete: true,
      tests: snapshot(true)
    };
    try {
      global.__wpt_results = result;
      global.__wpt_done = true;
    } catch (e) {}
    var harnessStatus = { status: finishedStatus, message: finishedMessage };
    var callbacks = completionCallbacks.slice();
    for (var i = 0; i < callbacks.length; i++) {
      try {
        callbacks[i].callback.call(callbacks[i].thisObject, tests, harnessStatus);
      } catch (e) {}
    }
  }

  function finishHarness() {
    if (finished) return;
    finished = true;
    var index = 0;
    function runTeardown() {
      if (index >= teardownFns.length) {
        publishComplete();
        return;
      }
      var fn = teardownFns[index++];
      try {
        var result = fn();
        if (result && typeof result.then === 'function') {
          result.then(function () { runTeardown(); }, function (e) {
            if (!finishedMessage) finishedMessage = 'teardown failed: ' + errorMessage(e);
            finishedStatus = 1;
            runTeardown();
          });
          return;
        }
      } catch (e) {
        if (!finishedMessage) finishedMessage = 'teardown failed: ' + errorMessage(e);
        finishedStatus = 1;
      }
      runTeardown();
    }
    runTeardown();
  }

  function runTest(test) {
    currentTest = test;
    test.startTime = Date.now();
    if (typeof test.fn !== 'function') {
      if (test.kind === 'async') {
        // async_test(name) without callback is completed manually via done().
        return;
      }
      test._finishWith(PASS, '');
      return;
    }
    try {
      var result = test.fn.call(test, test);
      if (test.kind === 'promise') {
        if (!result || typeof result.then !== 'function') {
          test._finishWith(FAIL, 'promise_test function did not return a Promise');
          return;
        }
        result.then(function () {
          if (test.phase !== 'done' && test.phase !== 'cleanup') test.done();
        }, function (e) {
          if (test.phase !== 'done' && test.phase !== 'cleanup') test.fail(e);
        });
      } else if (test.kind === 'test') {
        if (result && typeof result.then === 'function') {
          result.then(function () {
            if (test.phase !== 'done' && test.phase !== 'cleanup') test.done();
          }, function (e) {
            if (test.phase !== 'done' && test.phase !== 'cleanup') test.fail(e);
          });
        } else if (test.phase !== 'done' && test.phase !== 'cleanup') {
          test.done();
        }
      } else {
        if (result && typeof result.then === 'function') {
          result.then(function () {}, function (e) {
            if (test.phase !== 'done' && test.phase !== 'cleanup') test.fail(e);
          });
        }
      }
    } catch (e) {
      if (test.phase !== 'done' && test.phase !== 'cleanup') test.fail(e);
    }
  }

  function advance() {
    if (running || finished) return;
    running = true;
    try {
      while (true) {
        if (currentIndex >= tests.length) {
          running = false;
          finishHarness();
          return;
        }
        var test = tests[currentIndex];
        if (test.phase === 'done') {
          currentIndex++;
          continue;
        }
        runTest(test);
        if (test.phase === 'done') {
          currentIndex++;
          continue;
        }
        // Async test is still pending; completion will call advance() again.
        running = false;
        return;
      }
    } finally {
      running = false;
    }
  }

  function harnessError(error) {
    finishedStatus = 1;
    finishedMessage = error instanceof Error ? errorMessage(error) : errorMessage(error);
    for (var i = 0; i < tests.length; i++) {
      if (tests[i].status === null || tests[i].status === undefined) {
        tests[i].status = FAIL;
        tests[i].message = 'harness error: ' + finishedMessage;
      }
    }
    finished = true;
    publishComplete();
  }

  function runSetup(index) {
    if (index >= setupFns.length) {
      advance();
      return;
    }
    try {
      var result = setupFns[index]();
      if (result && typeof result.then === 'function') {
        result.then(function () { runSetup(index + 1); }, function (e) { harnessError(e); });
        return;
      }
    } catch (e) {
      harnessError(e);
      return;
    }
    runSetup(index + 1);
  }

  function startHarness() {
    if (started) return;
    started = true;
    publishPartial();
    var callbacks = startCallbacks.slice();
    for (var i = 0; i < callbacks.length; i++) {
      try {
        callbacks[i].callback.call(callbacks[i].thisObject);
      } catch (e) {}
    }
    runSetup(0);
  }

  global.add_start_callback = function (callback, thisObject) {
    if (typeof callback !== 'function') return;
    startCallbacks.push({ callback: callback, thisObject: thisObject });
    if (started) {
      try { callback.call(thisObject); } catch (e) {}
    }
  };

  global.add_completion_callback = function (callback, thisObject) {
    if (typeof callback !== 'function') return;
    completionCallbacks.push({ callback: callback, thisObject: thisObject });
    if (finished) {
      try {
        callback.call(thisObject, tests, { status: finishedStatus, message: finishedMessage });
      } catch (e) {}
    }
  };

  function registerTest(test) {
    tests.push(test);
    publishPartial();
    if (started && !finished) {
      // A test added from a callback after start: execute it after current one.
      advance();
    }
    return test;
  }

  function normalizeTestArgs(arg1, arg2) {
    // Standard WPT API is fn-first: test(fn, name). Some callers use the
    // name-first form test(name, fn); accept both. async_test(name) without a
    // callback is also valid.
    if (typeof arg1 === 'function') {
      return { name: arg2, fn: arg1 };
    }
    if (arg2 === undefined && typeof arg1 === 'string') {
      return { name: arg1, fn: undefined };
    }
    return { name: arg1, fn: arg2 };
  }

  global.test = function (arg1, arg2, options) {
    var args = normalizeTestArgs(arg1, arg2);
    return registerTest(new Test(args.name, args.fn, 'test'));
  };

  global.async_test = function (arg1, arg2, options) {
    var args = normalizeTestArgs(arg1, arg2);
    return registerTest(new Test(args.name, args.fn, 'async'));
  };

  global.promise_test = function (arg1, arg2, options) {
    var args = normalizeTestArgs(arg1, arg2);
    return registerTest(new Test(args.name, args.fn, 'promise'));
  };

  global.setup = function (func) {
    if (typeof func === 'function') setupFns.push(func);
  };

  global.promise_setup = function (func) {
    if (typeof func === 'function') setupFns.push(func);
  };

  global.teardown = function (func) {
    if (typeof func === 'function') teardownFns.push(func);
  };

  global.add_cleanup = function (func) {
    if (currentTest && currentTest.phase !== 'done') currentTest.add_cleanup(func);
    else if (typeof func === 'function') globalCleanups.push(func);
  };

  global.done = function () {
    if (currentTest && currentTest.phase !== 'done' && currentTest.phase !== 'cleanup') {
      currentTest.done();
    } else if (!finished) {
      finishHarness();
    }
  };

  global.promise_rejects_js = function (test, expected, promise, description) {
    return Promise.resolve(promise).then(function (value) {
      fail(prefix(description) + 'expected promise to reject, but it fulfilled with ' + formatValue(value));
    }, function (error) {
      if (expected && !(error instanceof expected)) {
        fail(prefix(description) + 'expected rejection with ' + (expected.name || 'constructor') +
          ' but got ' + errorMessage(error));
      }
      return error;
    });
  };

  global.promise_rejects_dom = function (test, name, promise, description) {
    return Promise.resolve(promise).then(function (value) {
      fail(prefix(description) + 'expected promise to reject, but it fulfilled with ' + formatValue(value));
    }, function (error) {
      if (!error || error.name !== name) {
        fail(prefix(description) + 'expected rejection with ' + name + ' but got ' + errorMessage(error));
      }
      return error;
    });
  };

  global.promise_rejects_exactly = function (test, expected, promise, description) {
    return Promise.resolve(promise).then(function (value) {
      fail(prefix(description) + 'expected promise to reject, but it fulfilled with ' + formatValue(value));
    }, function (error) {
      if (error !== expected) {
        fail(prefix(description) + 'expected exact rejection ' + formatValue(expected) +
          ' but got ' + errorMessage(error));
      }
      return error;
    });
  };

  function onLoad() {
    startHarness();
  }

  if (document.readyState === 'complete') {
    setTimeout(onLoad, 0);
  } else {
    global.addEventListener('load', onLoad, false);
  }
})(window);
