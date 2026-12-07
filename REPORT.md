# Part 1 report

I found six bugs, ranked below by customer impact. None of them is in the
measurement calculation itself. All six are in configuration or in the code
around it.

| # | Bug | Effect |
|---|---|---|
| 1 | Retried pages are counted twice | Totals too high, and different on every run |
| 2 | Jobs with a failed page never complete | Large jobs wait 20 s and end as stuck |
| 3 | Two sheets in large sets receive the same label | Incorrect area for some pages |
| 4 | The measurement memo ignores drawing scale | A whole job receives an earlier upload's numbers |
| 5 | Calls to the vision service are not limited to 10 at a time | Slow at busy times, and some pages dropped |
| 6 | API timestamps are labelled UTC but are Chicago time | Every timestamp is 6 hours off |

## How to run

Requires Python 3.8+ and pytest (`pip install pytest`).

From `takeoff-pipeline/`:

```
git checkout original-with-tests
python -m pytest tests/test_escalation.py -q     # 8 failed, 1 passed

git checkout main
python -m pytest -q                              # 37 passed
```

`original-with-tests` is the original code with only the new tests added. The
one test that passes there is a guard for the label fix.

The tests above check each bug on its own. To see the overall effect on a real job,
I ran a 300-page job after each fix: `python -m scripts.run_job --pages 300`.

| After fixing | Measured pages | Total (sq ft) | Status | Time |
|---|---|---|---|---|
| Nothing | 310 | 62,827.52 | stuck | 20.01 s |
| Bug 1 | 297 | 59,659.31 | stuck | 20.02 s |
| Bug 2 | 297 | 59,659.31 | complete | 0.10 s |
| Bug 3 | 297 | 59,329.34 | complete | 0.10 s |

The correct count is 297: pages 97, 194 and 291 are corrupt and cannot be
measured.

Bugs 4 to 6 only show up across several jobs (memo, limit) or in timestamps,
so they don't change this single run.

After the fixes, running this job again always gives the same total. On the
original code, the total changed every time.

## Bugs

### 1. Retried pages are counted twice

**Cause.** A page's result is saved, then a progress update is sent. The
update fails 4% of the time, and the whole page is then retried. The result's
database key included the invocation ID, which is new on every attempt, so the
retry was saved as a second result.

**Why this symptom.** Every duplicate adds a page's area to the total again,
so totals came out too high. The failures are random, so a different number
of pages was duplicated each run, and the total kept changing.

**Why larger customers.** Each page has a 4% chance of being duplicated, so a
300-page set gets about 12 duplicates on average, while a 10-page set usually
gets none.

**Why the tests missed it.** In every test that runs a full job, the progress
update was faked so it never failed, so a retry never happened. One existing
test actually required the bug: it checked that retries get different keys
(see "Test changed").

**Fix.** The key is now built from the job and page only (`core/ids.py`,
`core/models.py`). A retry produces the same key, and the database rejects it.

**Evidence.**
- `test_retried_page_is_counted_once` (one page, forced to retry): saved
  twice before the fix, once after.
- 300-page job: 310 pages measured before the fix (13 counted twice),
  297 after, which is correct. The run had 13 progress failures, one for
  each duplicate.

### 2. Jobs with a failed page never complete

**Cause.** A job counts as finished when "pages done" equals the page count.
Failed pages were not counted, so a job with a corrupt page could never
finish. It waited 20 s and was then marked "stuck".

**Why this symptom.** Every page number divisible by 97 is corrupt, so every
set of 97 pages or more waited 20 s. This is the slowness customers reported.

**Why the tests missed it.** No existing test runs more than 8 pages, so none
reaches page 97.

**Together with bug 1.** Take a 100-page job with one corrupt page: it should
end with 99 pages done. If one page is also counted twice (bug 1), "pages
done" reaches 100, so the job shows "complete", but its total includes one
page twice. The status looks normal while the total is wrong.

**Fix.** A job now finishes when done plus failed pages equals the page count
(`scheduler/completion.py`).

**Evidence.**
- `test_job_with_a_corrupt_page_completes` (100 pages, one corrupt): "stuck"
  before the fix, "complete" after.
- 300-page job: stuck after 20.02 s before, complete in 0.10 s after.

### 3. Two sheets in large sets receive the same label

**Cause.** Sheets are labelled A-01 to A-99, then B-01 and so on. The code
worked out the letter in groups of 100 but the number in groups of 99, so the
two drifted apart. Pages 100 and 199 were both labelled B-01 (as were 200 and
299, 300 and 399, 400 and 499). A page's image is made from its label, so both
pages got the same area, and one of the two drawings was never measured.

**Why larger customers.** Only sets of 199 pages or more are affected, about
one page in 100.

**Why the tests missed it.** No existing test looks at a page above 8.

**Fix.** The letter and number now both use groups of 99: pages 1-99 are A-01
to A-99, pages 100-198 are B-01 to B-99 (`workers/render.py`). This matches
the examples in the original code's own comment: page 1 is A-01 and page 150 is B-51.

**Evidence.**
- `test_sheet_labels_are_unique`: 500 pages had only 496 different labels
  before the fix, 500 after.
- 300-page job: the total changed from 59,659.31 to 59,329.34 sq ft, because
  the affected pages are now measured as their own drawings.

### 4. The measurement memo ignores drawing scale

**Cause.** The memo stores past measurements so the same plans are not
measured twice. It recognised a plan set by sheet size and page count only,
not scale. So the same sheets at scale 48 and at scale 96 looked identical,
and the second upload got the first upload's numbers.

**Why some customers.** It only happens when the same plans are uploaded again
at a different scale within an hour. Larger accounts that send out revised
drawings often do this; occasional users rarely do. Nothing looks wrong when
it happens: the job finishes quickly and shows as complete.

**Why the tests missed it.** The memo test only checks that identical sets
match. Nothing checks that different sets do not.

**Fix.** Scale is now part of how a plan set is recognised
(`api/schemas.py`). Uploading exactly the same set again still uses the memo.
Old memo entries will not match after the fix, so for the first hour some
re-uploads are measured again.

**Evidence.** `test_memo_does_not_mix_up_scales`: page 1 of the scale-96 job
showed 191.3 sq ft (the scale-48 number) before the fix, 28.67 sq ft (correct)
after.

### 5. Calls to the vision service are not limited to 10 at a time

**Cause.** The vision service only accepts 10 calls at a time across the whole
account. A setting, `shared_gate`, makes all jobs share one limit of 10. It was
written under `[vision]` in `settings.toml`, but the code only reads it from
`[flags]`. So it was ignored, and every job got its own limit of 10.

**Why "slow some mornings".** One job on its own is fine. When several run at
once, calls over 10 are rejected and retried, which slows everything down. A
page rejected 4 times in a row is given up on, and its area is missing from
the total. Jobs overlap most when people start work at the same time, usually
in the morning.

**Why the tests missed it.** No test runs two jobs at once, or reads the real
`settings.toml`.

**Fix.** Moved the line to `[flags]`.

**Evidence.** `test_concurrent_jobs_are_not_throttled` (5 jobs at once): 109 to
300 rejected calls across 8 runs before the fix, 0 after.

### 6. API timestamps are labelled UTC but are Chicago time

**Cause.** Times are stored in Chicago time. The API sent them out marked as
UTC (with a `Z` on the end) without converting them first.

**Why some customers.** It affects everyone who reads times from the API.
No numbers change, but every time is 6 hours off. Anyone checking which jobs
ran "this morning" would look at the wrong hours.

**Why the tests missed it.** The existing test only checks that the time is
marked as UTC, not that the time itself is correct.

**Fix.** The API now converts times to UTC before sending them
(`api/serializers.py`). What is stored in the database is unchanged.

**Evidence.** `test_api_timestamps_are_utc`: 21,600 s (6 hours) off before the
fix, under 2 s after.

## Test changed

- **Old test:** `test_receipts_are_unique_per_invocation` (in `test_worker.py`)
  checked that a retried page gets a different key.
- **Why that was wrong:** a different key is what let the retry be saved
  twice. That is bug 1.
- **New test:** `test_receipts_identify_the_page_not_the_attempt` checks that
  a retried page gets the same key.

## Ruled out

| Looked wrong | Why it is fine | Evidence |
|---|---|---|
| `increment_done` could have a race condition: it reads the count, then writes it | Both steps happen inside one locked step | Existing test: 32 threads × 25 additions = exactly 800 |
| The vision service giving different numbers | The same page always gives the same number | Fixed code: the 300-page job gives 59,329.34 sq ft every run |
| Unit conversion | The constant is correct | 0.3048² = 0.09290304, the value in `units.py` |
| Memo expiry | Entries expire correctly; the problem was the key (bug 4) | Existing `test_ttl_cache_expires` |
| Progress capped at 100% | Only affects what is displayed | It did hide bug 1 from the dashboards: 310 of 300 pages still showed 100% |

## Part 2 question: running each page in its own Lambda

**Keeping to 10 calls at a time.** The limit is shared by every job and every
environment on the account. A lock inside one program, or a Step Functions
setting, only limits that one program or run. So the limit has to live
somewhere they all share:

- **A DynamoDB table with 10 slots.** Each Lambda takes a free slot before
  calling the vision service and gives it back afterwards. Slots expire after
  a while, so a crashed Lambda cannot keep one forever.
- **Or one queue in front of the vision service**, processed 10 at a time.

Either way, rejected calls should still be retried after a short wait, since
other callers use the service too.

**Fixes that need a different approach in Lambda.** Each Lambda runs
separately with its own memory, so anything that relied on shared memory has
to move to a shared service:

| Fix | Locally | In Lambda |
|---|---|---|
| Shared limit (bug 5) | A lock in memory | A shared count of 10 slots in DynamoDB that every Lambda checks |
| One key per page (bug 1) | The database refuses a duplicate | DynamoDB is told to save a page only if it isn't already saved |
| Completion check (bug 2) | A loop counting finished pages | Step Functions reports when every page is done, so no counting needed |
| Memo (bug 4) | Measurements kept in memory | Measurements kept in DynamoDB, so every Lambda can read them |

## Note for customer success

> Hi [name],
>
> You mentioned that takeoff totals have felt less reliable recently, and
> that the app has sometimes been slow. You were right, and we have fixed the
> causes as of [DATE].
>
> The main problem was that some pages were being counted twice, which made
> totals a few percent too high. In a few less common cases, a page could
> also be measured incorrectly or left out.
>
> Separately, the app felt slow at times for two reasons. When many people
> uploaded at the same time, usually in the morning, our measuring service
> was given more work at once than it accepts, so requests had to wait and
> try again. And for larger plan sets, the app waited longer than it needed
> to before marking the job as finished. Both are fixed.
>
> Totals from [DATE] onward are accurate, and running the same plans twice
> now gives the same total.
>
> If you are relying on a total from before [DATE], we recommend running
> those plans again.
>
> As before, if a page in your upload cannot be read, it is not included in
> the total, and the result shows how many pages were left out.

[DATE] is the date the fix is released.

## Confidence

**What I'm confident about.** I'm confident the six bugs I found are real and fixed.
Each one has a test that fails on the original code and passes after my fix,
and a before/after number to back it up.

**What I'm less sure about.** I can't say for certain that I found
everything. I found these by reading the code closely. The existing tests
gave me no hints, and they only ran small jobs, so there may be something I
missed.

**What I suspect but couldn't prove:**
- **Production may share memo results between customers.** Locally, the memo
  recognises a plan set only by its size, scale and page count, not by who
  uploaded it or what is in the file, and one memo is shared by every job.
  If production works the same way, two customers with different plans of
  the same size, scale and page count would get each other's numbers. I
  can't see how production builds this, so I can't confirm it.
- **I'm not sure which bug explains "slow some mornings".** Bug 5 fits best,
  because it only causes slowness when several jobs run at once, which is
  most likely when everyone starts work. But bug 2 made every large job wait
  20 seconds at any time of day, and in my tests that caused far more of the
  slowness.
- **Fixing bug 5 could make large jobs show as "stuck" at busy times.** Extra
  calls now wait their turn instead of being rejected. Locally a vision call
  takes milliseconds, so the wait is tiny. If a real call takes a second or
  two, a 500-page job sharing 10 slots would need about a minute, well past
  the 20-second limit before a job is marked "stuck".
- **I can't tell which bugs came with the release.** The code has no
  history. Bug 5 is the most likely, since it is purely a settings change
  and the release was described as "config and plumbing".

**Other issues I'd fix next.** I found and reproduced these while
investigating. I kept this change focused on the complaint, but I'd
recommend fixing them soon:
- **A job marked "stuck" is never marked complete later.** The completion
  check only runs until the 20-second limit. Once it marks a job "stuck", it
  stops checking, and nothing else updates the status. The pages keep
  running and finish, but the job stays "stuck". I reproduced this: a
  300-page job marked stuck early still said "stuck" after all its pages had
  finished. Combined with the risk above, a slow job at a busy time could
  stay "stuck".
- **`shared_gate` is off by default.** If the code can't find the setting,
  it quietly uses "off" (`flags.py`, `defaults.py`), and the settings loader
  accepts a setting in any section without warning. That is exactly why bug
  5 went unnoticed. I'd make "on" the default, since off is the unsafe
  choice for an account-wide limit, and add a check that flags settings in
  the wrong section.


**What I'd look at next:**
1. **Jobs in production with more saved results than pages.** This directly
   measures how often bug 1 happened, shows which customers were affected,
   and those totals could be corrected by removing the duplicates.
2. **How the production memo recognises plan sets.** This would confirm or
   rule out the risk of customers sharing each other's results.
3. **Rejected vision calls by hour of day.** If they cluster in the
   mornings, that confirms bug 5 is behind "slow some mornings", which I
   couldn't settle from local tests.
4. **The release's config changes.** Checking whether the release moved the
   `shared_gate` line would confirm that bug 5 arrived with it, and show
   whether anything else in the settings changed at the same time.   

**What would change my mind.** If no production job has more saved results
than pages, then bug 1 isn't happening there. The brief says this code has
the same control flow as production, so I'd expect the same duplicates if it
were. In that case I'd rank bugs 3, 4 and 5 as the main causes of the
complaint.
