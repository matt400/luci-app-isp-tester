'use strict';

/* stand-in for the router's uloop module: the unit tests only load the
 * collector's modules, they never start the loop */
function timer() { return { set: () => true, cancel: () => true }; }
/* (a test that wants to see what would be started sets global.ULOOP_PROCESS) */
function process(...a) { return global.ULOOP_PROCESS ? global.ULOOP_PROCESS(...a) : null; }
function handle() { return null; }

export { timer, process, handle };
