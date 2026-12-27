'use strict';

/* a command's output is whole although other children end meanwhile (their
 * SIGCHLD interrupts the read of the pipe) */

import * as fs from 'fs';
import * as uloop from 'uloop';
import { eq, ok, done } from './t.uc';
import { cmd_read } from '../../root/usr/share/isp-tester/lib/common.uc';

eq('as printed', [ cmd_read('echo a; echo b'), cmd_read('printf x'), cmd_read('true'), cmd_read('false') ], [ 'a\nb\n', 'x', '', '' ]);
eq('a long one', length(cmd_read('head -c 200000 /dev/zero | tr "\\\\0" x')), 200000);
eq('killed before its end: not known, and it does not hang', cmd_read('echo half; kill -9 $$'), null);
eq('no such command', cmd_read('/nonexistent/tool 2>/dev/null'), '');

const SLOW = 'for i in 1 2 3 4; do sleep 0.1; echo $i; done';
let plain = null, whole = [];
/* children that end every few hundredths of a second while SLOW is read */
let kids = () => { for (let i = 1; i < 12; i++) uloop.process('/bin/sh', [ '-c', `sleep 0.${i < 10 ? '0' : ''}${i * 3 % 100}` ], null, () => null); };
uloop.init();
uloop.timer(10, () => {
	kids();
	let p = fs.popen(SLOW, 'r');
	plain = p.read('all');
	p.close();
	for (let i = 0; i < 5; i++) { kids(); push(whole, cmd_read(SLOW)); }
	uloop.end();
});
uloop.run();
uloop.done();
ok('(a plain read is cut short here, else this shows nothing)', plain != '1\n2\n3\n4\n', plain);
eq('read to the end every time', uniq(whole), [ '1\n2\n3\n4\n' ]);

done('test_cmd_read');
