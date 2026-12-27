import { depValue, depLabel } from './mod-dep.js';
window.__results.moduleMain = 'main:' + depValue + '/' + depLabel();
window.__results.order.push('module-main');
