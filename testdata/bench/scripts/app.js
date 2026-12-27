(function () {
  var root = document.getElementById('main');
  if (!root) return;
  root.setAttribute('data-bench-ready', '1');
  var first = root.querySelector('.card');
  if (first) first.setAttribute('data-first', 'true');
  var cards = root.querySelectorAll('.card');
  if (cards && cards.length) {
    cards[0].setAttribute('data-count', String(cards.length));
  }
  window.__benchFixtureLoaded = true;
  console.log('bench fixture ready');
})();
