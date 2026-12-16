import { afterEach, expect, it, vi } from 'vitest';
import { deleteJobs } from './api';

vi.mock('./config', () => ({
  getApiBase: () => '/backend',
  authHeaders: () => ({}),
}));

afterEach(() => vi.unstubAllGlobals());

it('bounds bulk delete requests and reports only jobs that are gone', async () => {
  const fetch = vi.fn()
    .mockResolvedValueOnce(new Response(null, { status: 204 }))
    .mockResolvedValueOnce(new Response(null, { status: 503 }))
    .mockRejectedValueOnce(new Error('Connection lost'))
    .mockResolvedValueOnce(new Response('not found', { status: 404 }))
    .mockResolvedValueOnce(new Response('<html>Sign in</html>'))
    .mockResolvedValueOnce(new Response(null, { status: 204 }));
  vi.stubGlobal('fetch', fetch);

  const deletion = deleteJobs([1, 2, 3, 4, 5, 6]);

  expect(fetch).toHaveBeenCalledTimes(4);
  await expect(deletion).resolves.toEqual(new Set([1, 4, 6]));
  expect(fetch).toHaveBeenCalledTimes(6);
  expect(fetch).toHaveBeenLastCalledWith('/backend/api/jobs/6', expect.objectContaining({ method: 'DELETE' }));
});
