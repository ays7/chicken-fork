(function () {
  var now = new Date();
  var month = now.getMonth() + 1;
  var day = now.getDate();
  var isWinter = (month === 12 && day >= 12) || (month === 1 && day <= 8);

  if (!isWinter) {
    return;
  }

  function applyWinterIcons() {
    var icons = document.querySelectorAll('img.brand-icon, img.hero-logo');
    for (var i = 0; i < icons.length; i++) {
      icons[i].src = 'winter/ChickenFork.png';
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', applyWinterIcons);
  } else {
    applyWinterIcons();
  }
})();
