import { readFile } from 'node:fs/promises';
import { after, before, test } from 'node:test';
import { assertFails, assertSucceeds, initializeTestEnvironment } from '@firebase/rules-unit-testing';
import { collection, deleteDoc, doc, getDocFromServer, getDocsFromServer,
  runTransaction, serverTimestamp, setDoc, updateDoc } from 'firebase/firestore';

let env;
let db;
const sample = () => ({
  kind: 'problem',
  area: 'bluetooth',
  message: 'Sound cuts out.\nThe screen was locked.',
  version: '10.6.9',
  createdAt: serverTimestamp(),
});
const inbox = client => collection(client, 'appFeedback');

before(async () => {
  const rules = await readFile(new URL('../../firestore.rules', import.meta.url), 'utf8');
  env = await initializeTestEnvironment({
    projectId: 'demo-vybe-feedback',
    firestore: { host: '127.0.0.1', port: 8080, rules },
  });
  db = env.authenticatedContext('tester', { email_verified: true }).firestore();
});
after(async () => { await env?.cleanup(); });

test('verified app user can submit all three types', async () => {
  for (const fields of [{}, {kind: 'idea', area: null}, {kind: 'praise', area: null, message: ''}]) {
    const report = doc(inbox(db));
    await assertSucceeds(runTransaction(db, async transaction => {
      transaction.set(report, {...sample(), ...fields});
    }));
  }
});

test('no app account can browse, read back, replace or delete reports', async () => {
  const ref = doc(inbox(db));
  await assertSucceeds(setDoc(ref, sample()));
  const other = env.authenticatedContext('other', {email_verified: true}).firestore();
  for (const client of [db, other, env.unauthenticatedContext().firestore()]) {
    const target = doc(inbox(client), ref.id);
    await assertFails(getDocFromServer(target));
    await assertFails(getDocsFromServer(inbox(client)));
    await assertFails(setDoc(target, sample()));
    await assertFails(updateDoc(target, {message: 'edited'}));
    await assertFails(deleteDoc(target));
  }
});

test('guests, unverified accounts and invalid payloads are rejected', async () => {
  for (const client of [env.unauthenticatedContext(), env.authenticatedContext('unverified', {email_verified: false})]) {
    await assertFails(setDoc(doc(inbox(client.firestore())), sample()));
  }
  for (const invalid of [
    {email: 'unexpected'}, {message: '  \n'}, {message: 'x'.repeat(1001)},
    {kind: 'unknown'}, {area: null}, {area: 'invalid'}, {kind: 'idea'},
    {version: 'unknown'}, {createdAt: new Date(0)},
  ]) {
    await assertFails(setDoc(doc(inbox(db)), {...sample(), ...invalid}));
  }
});
