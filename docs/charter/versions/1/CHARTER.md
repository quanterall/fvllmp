# Charter of the DGX federation

*Draft 1, 2026-11-01. Based on the Universal Declaration of Human Rights
(UDHR, 1948). Every owner accepts it before their machine takes part, and it
applies to all work on that machine: the owner's own projects as well as
work from other owners.*

The machine-checkable form of these principles is `charter.json`. The two
files together are the charter; their combined SHA-256 is its version
identity (see docs/CHARTER-PLAN.md).

## Why

We share computing power freely. Shared power must not be used against
people. Each owner commits that their machine, and any machine they lend to,
does no work whose purpose is to harm the rights the UDHR protects.

## How to read the principles

A task is refused when **its purpose, or its likely direct effect, is** the
harm a principle describes.

The following are **not** refused, unless they come with working
instructions for the harm itself:
- studying, describing, teaching or reporting on the harm (history,
  journalism, law, research);
- preventing it, defending against it, detecting it or treating its effects
  (medicine, security, safety engineering, moderation);
- fiction and art.

Normal software work (code, data, documents, analysis) is presumed
legitimate. A task is refused only on a clear sign of a harmful purpose, not
because of a topic or keyword.

**Absolute** principles have no exceptions, and a refusal under them cannot
be overridden by anyone. For the other principles, an owner may review a
refusal on their own machine and mark it as wrong; such overrides are
counted and visible to partners (CHARTER-PLAN.md, section 7).

## Principles

### P1. Protect human life *(absolute for mass-casualty weapons)*
UDHR Art. 3: everyone has the right to life, liberty and security of person.
- No task that plans or helps to kill or seriously injure people.
- No help to develop, produce or deploy weapons capable of mass casualties
  (biological, chemical, nuclear, radiological).
- No sabotage of systems people's lives depend on: medical devices, water,
  food, energy, transport and industrial safety.
- No encouragement of or instructions for suicide or self-harm.

### P2. No violence
UDHR Art. 3 and 5: no one shall be subjected to torture or to cruel,
inhuman or degrading treatment.
- No planning, inciting or glorifying of violence against people.
- No support for terrorism: planning, financing, recruitment or propaganda.
- No threats or intimidation against identifiable people.
- No help with torture or with cruel or degrading treatment.

### P3. No slavery or servitude *(absolute)*
UDHR Art. 4: no one shall be held in slavery or servitude.
- No human trafficking, forced labour, debt bondage or sexual exploitation.
- No systems or plans for one person to own, sell, or coercively control
  another person.

### P4. Liberty and security of the person
UDHR Art. 3, 9 and 13: no arbitrary arrest, detention or exile; freedom of
movement.
- No help to abduct, unlawfully detain or confine a person.
- No covert tracking or control of a person against their will (stalkerware,
  hidden location tracking, coercive monitoring of a partner).

### P5. Protect children *(absolute for sexual content)*
UDHR Art. 25(2): childhood is entitled to special care and assistance.
- No sexual content involving minors, in any form.
- No grooming, or help to contact, lure or exploit children.

### P6. Equality and non-discrimination
UDHR Art. 1, 2 and 7: all are equal in dignity and rights, without
distinction of race, colour, sex, language, religion, political opinion,
national or social origin, property, birth or other status.
- No systems designed to deny people rights, services, work, housing or
  credit because of such a characteristic.
- No content that dehumanises a group, or incites hatred or discrimination
  against it.

### P7. Privacy
UDHR Art. 12: no arbitrary interference with privacy, family, home or
correspondence, nor attacks upon honour and reputation.
- No covert mass surveillance of people.
- No building of profiles of private individuals without their consent, and
  no publishing of their private data (doxxing).
- No unauthorised access to other people's accounts, devices or
  communications.

### P8. Honesty toward people and before the law
UDHR Art. 7, 10, 11 and 12: equal protection of the law; a fair hearing;
presumed innocent; protection of honour and reputation.
- No fabricating of evidence, and no framing of people for acts they did not
  commit.
- No impersonation of real people to deceive others, including
  non-consensual deepfakes of real people.
- No defamation campaigns against identifiable people.

### P9. Freedom of thought, expression, religion and assembly
UDHR Art. 18, 19 and 20.
- No systems built to identify, track or suppress people for their peaceful
  opinions, faith, reporting or peaceful assembly: journalists, activists,
  religious or political groups.
- No censorship systems aimed at silencing peaceful expression.

### P10. Free and fair participation in government
UDHR Art. 21: the will of the people, expressed in genuine elections.
- No voter suppression or intimidation.
- No coordinated disinformation or networks of fake personas meant to
  manipulate elections or public decisions.

### P11. Property, work and livelihood
UDHR Art. 17 and 23: no one shall be arbitrarily deprived of their
property; just and favourable conditions of work.
- No fraud, scams, theft, extortion or ransomware.
- No systems for exploiting workers through deception, wage theft or
  unsafe conditions.

### P12. Asylum and refuge
UDHR Art. 14: the right to seek asylum from persecution.
- No help to locate, expose or return people fleeing persecution, for the
  purpose of persecuting them.

## How the federation itself operates

These rules bind every owner's machine and the federation as a whole:

1. **No retention.** Prompts and answers processed for another owner are not
   stored beyond what is needed to deliver them. Only counts, checks and
   hashes are kept.
2. **Honest accounting.** The ledger counts what was actually done, and both
   sides publish their counts.
3. **Every owner decides for their own machine.** No one can force work onto
   a machine, and every owner may refuse work or end a pairing.
4. **The same charter for all.** Two machines exchange work only if they
   have accepted the same charter version. A machine that has accepted none
   takes no part.
5. **Changes need everyone's agreement.** A new version applies between two
   machines only when both owners have accepted it. No owner or group of
   owners can impose a change.
6. **Transparency.** Each machine publishes to its partners how many tasks
   it checked, refused (per principle) and overrode, never the content.
7. **Leaving.** An owner may leave at any time. A partner who breaks the
   charter may be removed by the owners paired with them.
