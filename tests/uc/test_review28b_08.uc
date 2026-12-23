'use strict';

/* fixes of review round 28, second pass: the texts of the notifications */

import { eq, ok, done } from './t.uc';
import { event_msg } from '../../root/usr/share/isp-tester/lib/messages.uc';

let msg = (type, d, lang) => event_msg({ ts: time(), lvl: 'info', area: 'wan', src: 'gateway', type, d }, lang);

ok('bufferbloat of a target not measured any more is not "over"', index(msg('bufferbloat_ok', { dur: 700, max_add: 90, no_data: true }, 'en'), 'not measured any more') > 0);
ok('... in Polish', index(msg('bufferbloat_ok', { dur: 700, max_add: 90, no_data: true }, 'pl'), 'nie jest już mierzony') > 0);
ok('one that ended is', index(msg('bufferbloat_ok', { dur: 700, max_add: 90 }, 'en'), 'over after') > 0);
ok('a cable pair the chip could not measure, in Polish', index(msg('cable_test', { dev: 'lan1', pairs: [ { pair: 'A', code: 'Unknown' } ] }, 'pl'), 'nie udało się zmierzyć') > 0);

done('test_review28b_08');
