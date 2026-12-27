/*
 * Minimal testharnessreport.js fallback for the local WPT adapter fixtures.
 * Renders a compact text log into #log (standard testharnessreport shape) and
 * exposes window.__wpt_report. Completion itself is published by testharness.js
 * on window.__wpt_results; the runner also appends its own bridge when serving
 * upstream testharness.js files.
 */
(function () {
  'use strict';

  function statusName(status) {
    if (status === 0) return 'PASS';
    if (status === 2) return 'TIMEOUT';
    if (status === 3) return 'NOTRUN';
    return 'FAIL';
  }

  function render(tests, harnessStatus) {
    try {
      var lines = [];
      var list = tests || [];
      for (var i = 0; i < list.length; i++) {
        var test = list[i];
        var line = statusName(test.status) + ' ' + String(test.name || '');
        if (test.message) line += ': ' + String(test.message);
        lines.push(line);
      }
      var statusText = 'OK';
      if (harnessStatus && harnessStatus.status === 1) statusText = 'ERROR';
      else if (harnessStatus && harnessStatus.status === 2) statusText = 'TIMEOUT';
      lines.push('Harness status: ' + statusText);
      if (harnessStatus && harnessStatus.message) lines.push(String(harnessStatus.message));

      var log = document.getElementById('log');
      if (!log) {
        log = document.createElement('div');
        log.id = 'log';
        if (document.body) document.body.appendChild(log);
      }
      log.textContent = lines.join('\n');
      window.__wpt_report = {
        complete: true,
        tests: list.length,
        status: statusText
      };
    } catch (e) {
      // The runner reads window.__wpt_results directly; DOM rendering is best effort.
    }
  }

  if (typeof add_completion_callback === 'function') {
    try {
      add_completion_callback(render);
    } catch (e) {}
  }
})();
