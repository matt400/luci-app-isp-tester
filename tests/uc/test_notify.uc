'use strict';

/* the size of one notification (lib/notify.uc) */

import { eq, ok, done } from './t.uc';
import { notify_fit, TEXT_MAX } from '../../root/usr/share/isp-tester/lib/notify.uc';

let l = [];
for (let i = 0; i < 25; i++) push(l, sprintf('%0250d', i));
let n = notify_fit(l, TEXT_MAX);
ok('a long list: as much as fits', n > 1 && n < 25 && length(join('\n', slice(l, 0, n))) <= TEXT_MAX);
eq('a short list: all of it', notify_fit(slice(l, 0, 3), TEXT_MAX), 3);
eq('one line over the limit: still sent', notify_fit([ sprintf('%05000d', 1), 'x' ], TEXT_MAX), 1);

done('test_notify');
