<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# What it executes

The [Common Executable] subset that the 39,695-model corpus study says is what
real processes actually use, plus some elements beyond it:
start and end events (including terminate and error end
events), user, service, send and **business rule tasks**, exclusive gateways
(with default flows), parallel fork and join, timer, message, conditional and
signal catch events, signal throw events, timer boundary events (on user
tasks, receive tasks and call activities), error boundary events on service,
send and call activity nodes, call activities, receive tasks and parallel
multi-instance activities. The
full list, and the reason for each refusal, is in
[what it refuses](what-it-refuses.md). Gateway conditions
are written in **FEEL**, the DMN expression language (`subject.amount > 50000`,
`task.outcome = "approved"`), validated at publish time and stored in the snapshot as source
text. One language serves gateway conditions and DMN decision tables alike, which is why this
package no longer carries an expression language of its own.
Everything else in BPMN's 244 collaboration-relevant elements — sub-processes,
the rest of the event taxonomy, complex and event-based gateways, compensation
markers — is rejected at
compile time with the element's id in the error, because silently ignoring an
element a business analyst drew is how a diagram and a system quietly become
about different processes.

[Common Executable]: https://www.omg.org/spec/BPMN/2.0.2
