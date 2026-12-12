// SPDX-License-Identifier: LicenseRef-GPL-3.0-with-Commons-Clause
// Copyright (c) 2026 Davor Hrg
package hr.hrg.fsmeta;

import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.net.StandardProtocolFamily;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicReference;

import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * The Java client's staged-build and {@code CLIENT_INFO} surface, against a fake Unix-socket server. Unix domain
 * sockets are a JDK/OS feature; the test skips where the platform refuses them, exactly like the daemon
 * integration tests.
 */
class FsMetaDaemonClientTest {

    @Test
    void subscribeV3AndStageFramesAreDecodedAndBuildControlIsSent() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            List<byte[]> control = new ArrayList<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    Frame hello = readFrame(channel);
                    assertEquals(0x01, hello.kind);
                    writeFrame(channel, 0x01, helloPayload(7));

                    Frame subscribe = readFrame(channel);
                    assertEquals(0x12, subscribe.kind);
                    ByteBuffer head = little(subscribe.payload);
                    assertEquals(3L, head.getLong());
                    assertEquals(2L, head.getLong());
                    assertEquals(1, Short.toUnsignedInt(head.getShort()));
                    assertEquals(1, Short.toUnsignedInt(head.getShort()));

                    ByteBuffer ready = little(new byte[18]);
                    ready.putShort((short) 1);
                    ready.putLong(7);
                    ready.putLong(6);
                    writeFrame(channel, 0x0e, ready.array());

                    ByteBuffer start = little(new byte[26]);
                    start.putShort((short) 1);
                    start.putLong(2);
                    start.putLong(1);
                    writeFrame(channel, 0x0f, start.array());

                    writeFrame(channel, 0x10, entry("build/classes/A.class", 0x20 | 0x02));

                    ByteBuffer end = little(new byte[43]);
                    end.putShort((short) 1);
                    end.putLong(2);
                    end.putLong(1);
                    writeFrame(channel, 0x11, end.array());

                    control.add(readFrame(channel).payload);
                    control.add(readFrame(channel).payload);
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            try (FsMetaDaemonClient client = FsMetaDaemonClient.connect(server.path, 3, 2, 1, true,
                    List.of(), List.of())) {
                assertEquals(7, client.serverGeneration());
                FsMetaDaemonClient.StageReady ready = (FsMetaDaemonClient.StageReady) client.nextEvent();
                assertEquals(1, ready.stage());
                assertEquals(7, ready.headBatch());
                assertEquals(6, ready.releasedThrough());

                FsMetaDaemonClient.StageBatchStart start = (FsMetaDaemonClient.StageBatchStart) client.nextEvent();
                assertEquals(2, start.generation());
                assertEquals(1, start.parent());

                FsMetaDaemonClient.StageChangeEvent change = (FsMetaDaemonClient.StageChangeEvent) client.nextEvent();
                assertEquals(1, change.stage());
                assertEquals("build/classes/A.class", change.name());
                assertEquals(0x20 | 0x02, change.flags());

                FsMetaDaemonClient.StageBatchEnd end = (FsMetaDaemonClient.StageBatchEnd) client.nextEvent();
                assertEquals(1, end.added());
                assertEquals(2, end.generation());

                client.sendBuildStarted(2);
                client.sendBuildDone(2, FsMetaDaemonClient.BUILD_OK);
            }
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());
            assertEquals(8, control.get(0).length);
            assertEquals(9, control.get(1).length);
            assertTrue(little(control.get(1)).get(8) == 0);
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void subscribeV2CarriesTheStageWithoutAStageCursor() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            AtomicReference<byte[]> subscribe = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind);
                    writeFrame(channel, 0x01, helloPayload(5));
                    Frame frame = readFrame(channel);
                    assertEquals(0x0b, frame.kind);
                    subscribe.set(frame.payload);
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();
            try (FsMetaDaemonClient client = FsMetaDaemonClient.connectV2(server.path, 4, 3, true,
                    List.of(), List.of())) {
                assertEquals(5, client.serverGeneration());
            }
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());
            ByteBuffer payload = little(subscribe.get());
            assertEquals(4L, payload.getLong());
            assertEquals(3, Short.toUnsignedInt(payload.getShort()));
            assertEquals(1, Short.toUnsignedInt(payload.getShort()));
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void appBatchFramesAreSentWithTheProducedStage() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            List<Frame> control = new ArrayList<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind);
                    writeFrame(channel, 0x01, helloPayload(0));
                    assertEquals(0x12, readFrame(channel).kind);
                    control.add(readFrame(channel));
                    control.add(readFrame(channel));
                    control.add(readFrame(channel));
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();
            try (FsMetaDaemonClient client = FsMetaDaemonClient.connect(server.path, 0, 0, 0, false,
                    List.of(), List.of())) {
                client.sendAppBatchStart(7, 1, 99);
                client.sendAppBatchFile(7, "build/classes/A$Inner.class", FsMetaDaemonClient.APP_CHANGE_UPSERT);
                client.sendAppBatchEnd(7, FsMetaDaemonClient.BUILD_OK);
            }
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());
            assertEquals(0x13, control.get(0).kind);
            ByteBuffer start = little(control.get(0).payload);
            assertEquals(7L, start.getLong());
            assertEquals(1, Short.toUnsignedInt(start.getShort()));
            assertEquals(0, Short.toUnsignedInt(start.getShort()));
            assertEquals(99L, start.getLong());
            assertEquals(0x14, control.get(1).kind);
            ByteBuffer file = little(control.get(1).payload);
            assertEquals(7L, file.getLong());
            assertEquals(FsMetaDaemonClient.APP_CHANGE_UPSERT, Byte.toUnsignedInt(file.get()));
            int nameLength = Short.toUnsignedInt(file.getShort());
            byte[] name = new byte[nameLength];
            file.get(name);
            assertEquals("build/classes/A$Inner.class", new String(name, StandardCharsets.UTF_8));
            assertEquals(0x15, control.get(2).kind);
            ByteBuffer end = little(control.get(2).payload);
            assertEquals(7L, end.getLong());
            assertEquals(FsMetaDaemonClient.BUILD_OK, Byte.toUnsignedInt(end.get()));
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void appBatchWithIdentitiesAreSentWithTheHashFlag() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            List<Frame> control = new ArrayList<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind);
                    writeFrame(channel, 0x01, helloPayload(0));
                    assertEquals(0x12, readFrame(channel).kind);
                    control.add(readFrame(channel));
                    control.add(readFrame(channel));
                    control.add(readFrame(channel));
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();
            try (FsMetaDaemonClient client = FsMetaDaemonClient.connect(server.path, 0, 0, 0, false,
                    List.of(), List.of())) {
                client.sendAppBatchStart(8, 1, 100, FsMetaDaemonClient.APP_FLAG_HASHES);
                client.sendAppBatchFileWithIdentity(8, "build/classes/B.class",
                        FsMetaDaemonClient.APP_CHANGE_UPSERT, 0x1234_5678L, 512L, 7L);
                client.sendAppBatchEnd(8, FsMetaDaemonClient.BUILD_OK);
            }
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());

            // The start frame must declare the hash flag, or the daemon refuses the 35-byte file frames.
            assertEquals(0x13, control.get(0).kind);
            ByteBuffer start = little(control.get(0).payload);
            assertEquals(8L, start.getLong());
            assertEquals(1, Short.toUnsignedInt(start.getShort()));
            assertEquals(FsMetaDaemonClient.APP_FLAG_HASHES, Short.toUnsignedInt(start.getShort()));

            // The file frame keeps the name and adds the identity after the name length.
            assertEquals(0x14, control.get(1).kind);
            ByteBuffer file = little(control.get(1).payload);
            assertEquals(8L, file.getLong());
            assertEquals(FsMetaDaemonClient.APP_CHANGE_UPSERT, Byte.toUnsignedInt(file.get()));
            int nameLength = Short.toUnsignedInt(file.getShort());
            assertEquals(0x1234_5678L, file.getLong());
            assertEquals(512L, file.getLong());
            assertEquals(7L, file.getLong());
            byte[] name = new byte[nameLength];
            file.get(name);
            assertEquals("build/classes/B.class", new String(name, StandardCharsets.UTF_8));
            assertEquals(35 + nameLength, control.get(1).payload.length);
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void clientInfoCarriesTheIdentityBetweenHelloAndSubscribe() throws Exception {
        List<Frame> sent = connectAndCapture(0x0108,
                socket -> FsMetaDaemonClient.connect(socket, 0,
                        new FsMetaDaemonClient.ClientIdentity("jcodebuddy-watch", "4.5.6", 4321)),
                2);
        assertClientInfo(sent.get(0), 4321, "jcodebuddy-watch", "4.5.6");
        assertEquals(0x12, sent.get(1).kind());
    }

    @Test
    void defaultIdentityIsSentEvenWhenTheCallerDoesNotPassOne() throws Exception {
        List<Frame> sent = connectAndCapture(0x0108, socket -> FsMetaDaemonClient.connect(socket, 0), 2);
        assertClientInfo(sent.get(0), FsMetaDaemonClient.ClientIdentity.defaults().pid(), "fsmeta-java", "");
        assertEquals(0x12, sent.get(1).kind());
    }

    @Test
    void clientInfoIsNotSentToADaemonOlderThan0108() throws Exception {
        // A 0x0107 daemon would end the connection on the unknown kind, so the first frame after HELLO is already
        // SUBSCRIBE_V3 and no CLIENT_INFO is written.
        List<Frame> sent = connectAndCapture(0x0107,
                socket -> FsMetaDaemonClient.connect(socket, 0, 0, 0, false, List.of(), List.of()), 1);
        assertEquals(0x12, sent.get(0).kind());
    }

    @Test
    void clientInfoIsClippedOnUtf8Boundaries() throws Exception {
        // 63 ASCII bytes plus a two-byte character exceed the 64-byte name cap; a naive 64-byte cut would split the
        // character, so the whole character is dropped. The version follows the same rule at 32 bytes.
        String name = "a".repeat(63) + "é";
        String version = "b".repeat(31) + "é";
        List<Frame> sent = connectAndCapture(0x0108,
                socket -> FsMetaDaemonClient.connect(socket, 0, 0, 0, false, List.of(), List.of(),
                        new FsMetaDaemonClient.ClientIdentity(name, version, 77)),
                2);
        assertClientInfo(sent.get(0), 77, "a".repeat(63), "b".repeat(31));
        assertEquals(0x12, sent.get(1).kind());
    }

    @Test
    void clientInfoKeepsValuesThatExactlyFitTheCaps() throws Exception {
        String name = "é".repeat(32); // 64 UTF-8 bytes, exactly the name cap
        String version = "é".repeat(16); // 32 UTF-8 bytes, exactly the version cap
        List<Frame> sent = connectAndCapture(0x0108,
                socket -> FsMetaDaemonClient.connectV2(socket, 0, 0, false, List.of(), List.of(),
                        new FsMetaDaemonClient.ClientIdentity(name, version, 9)),
                2);
        assertClientInfo(sent.get(0), 9, name, version);
        assertEquals(0x0b, sent.get(1).kind());
    }

    // ---------------------------------------------------------------- one-shot queries

    @Test
    void queryMatchPayloadCarriesThePatternSinceAndJsonFlag() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            AtomicReference<Frame> captured = new AtomicReference<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    Frame hello = readFrame(channel);
                    assertEquals(0x01, hello.kind());
                    // The client greets as 0x0109 now; that is the version the query family arrived in.
                    assertEquals(0x0109, Short.toUnsignedInt(little(hello.payload()).getShort()));
                    writeFrame(channel, 0x01, helloPayload(0x0109, 11));
                    Frame query = readFrame(channel);
                    // No CLIENT_INFO in between: the frame after HELLO is the question itself.
                    assertEquals(0x17, query.kind());
                    captured.set(query);
                    writeFrame(channel, 0x19, endPayload(0, 0, 0, 0, 11));
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            FsMetaDaemonClient.QueryResult result = FsMetaDaemonClient.query(server.path,
                    FsMetaDaemonClient.Query.match("*.java", "1h").withJson());
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());

            assertArrayEquals(matchQueryPayload("*.java", "1h", 0x01), captured.get().payload());
            assertEquals(11, result.generation());
            assertEquals(0, result.count());
            assertTrue(result.rows().isEmpty());
            assertNull(result.document());
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void queryReconcilePayloadCarriesTheRangeAndTheFilterSection() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            AtomicReference<Frame> captured = new AtomicReference<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind());
                    writeFrame(channel, 0x01, helloPayload(0x0109, 9));
                    Frame query = readFrame(channel);
                    assertEquals(0x17, query.kind());
                    captured.set(query);
                    writeFrame(channel, 0x19, endPayload(0, 0, 0, 0, 9));
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            FsMetaDaemonClient.QueryResult result = FsMetaDaemonClient.query(server.path,
                    FsMetaDaemonClient.Query.reconcile(7, 9, List.of("src/**"), List.of("*.class")));
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());

            assertArrayEquals(reconcileQueryPayload(7, 9, List.of("src/**"), List.of("*.class")),
                    captured.get().payload());
            assertEquals(9, result.generation());
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void typedRowsAreAppliedAtQueryEndAndCarryTheReconcileChangeBits() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind());
                    writeFrame(channel, 0x01, helloPayload(0x0109, 20));
                    assertEquals(0x17, readFrame(channel).kind());
                    writeFrame(channel, 0x18, queryEntry("src/A.java", 0x20 | 0x02, 5, 0xabcdL, 1234L));
                    writeFrame(channel, 0x18, queryEntry("build/old.class", 0x80 | 0x02, 0, 0, 99L));
                    writeFrame(channel, 0x19, endPayload(2, 1, 0, 1, 20));
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            FsMetaDaemonClient.QueryResult result = FsMetaDaemonClient.query(server.path,
                    FsMetaDaemonClient.Query.reconcile(3, 20, List.of(), List.of()));
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());

            assertEquals(2, result.count());
            assertEquals(2, result.rows().size());
            assertEquals(1, result.added());
            assertEquals(0, result.changed());
            assertEquals(1, result.deleted());
            assertEquals(20, result.generation());
            assertNull(result.document());

            FsMetaDaemonClient.QueryResult.Row addition = result.rows().get(0);
            assertEquals("src/A.java", addition.name());
            assertEquals(0x20 | 0x02, addition.entry().flags());
            assertEquals(5, addition.entry().sizeBytes());
            assertEquals(0xabcdL, addition.entry().contentHash());
            assertEquals(1234L, addition.entry().nameHash());
            assertEquals("src/A.java".getBytes(StandardCharsets.UTF_8).length, addition.entry().nameLength());

            FsMetaDaemonClient.QueryResult.Row deletion = result.rows().get(1);
            assertEquals("build/old.class", deletion.name());
            assertEquals(0x80 | 0x02, deletion.entry().flags());
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void queryJsonReturnsTheDocumentRatherThanRows() throws Exception {
        byte[] document = "[{\"name\": \"src/A.java\", \"size\": 5}]\n".getBytes(StandardCharsets.UTF_8);
        try (FakeServer server = FakeServer.start()) {
            AtomicReference<Frame> captured = new AtomicReference<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind());
                    writeFrame(channel, 0x01, helloPayload(0x0109, 4));
                    Frame query = readFrame(channel);
                    assertEquals(0x17, query.kind());
                    captured.set(query);
                    writeFrame(channel, 0x1a, document);
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            FsMetaDaemonClient.QueryResult result = FsMetaDaemonClient.query(server.path,
                    FsMetaDaemonClient.Query.find("*.java", "").withJson());
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());

            // `find --json` sets both bits: the answer is JSON, and it lists names.
            assertEquals(0x01 | 0x02, Byte.toUnsignedInt(captured.get().payload()[1]));
            assertEquals(new String(document, StandardCharsets.UTF_8), result.document());
            assertTrue(result.rows().isEmpty());
            assertEquals(0, result.count());
            assertEquals(0, result.generation());
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void queryErrorBatchTooOldBecomesTheProtocolException() throws Exception {
        try (FakeServer server = FakeServer.start()) {
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind());
                    writeFrame(channel, 0x01, helloPayload(0x0109, 60));
                    assertEquals(0x17, readFrame(channel).kind());
                    byte[] detail = "batch-too-old: batches start at 41, so generation 7 cannot be reconciled from"
                            .getBytes(StandardCharsets.UTF_8);
                    ByteBuffer error = ByteBuffer.allocate(2 + detail.length).order(ByteOrder.LITTLE_ENDIAN);
                    error.putShort((short) 2);
                    error.put(detail);
                    writeFrame(channel, 0x05, error.array());
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            FsMetaDaemonClient.ProtocolException failure = assertThrows(
                    FsMetaDaemonClient.ProtocolException.class,
                    () -> FsMetaDaemonClient.query(server.path,
                            FsMetaDaemonClient.Query.reconcile(7, 0, List.of(), List.of())));
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());

            assertEquals(FsMetaDaemonClient.ERROR_BATCH_TOO_OLD, failure.code());
            assertEquals("batch-too-old", failure.word());
            assertTrue(failure.getMessage().contains("batch-too-old"));
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
        }
    }

    @Test
    void queryRequestsAreValidatedBeforeTheyReachTheWire() {
        FsMetaDaemonClient.Query find = FsMetaDaemonClient.Query.find("*.java", "");
        assertEquals(FsMetaDaemonClient.Query.Command.MATCH, find.command());
        assertTrue(find.pathsOnly());

        FsMetaDaemonClient.Query reconcile = FsMetaDaemonClient.Query.reconcile(0, 0, null, null);
        assertEquals(FsMetaDaemonClient.Query.Command.RECONCILE, reconcile.command());
        assertTrue(reconcile.include().isEmpty());
        assertTrue(reconcile.exclude().isEmpty());

        // A null command is a caller bug, not "give me the default question".
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                null, "*.java", "", 0, 0, List.of(), List.of(), false, false));
        // `changed` is defined by its timestamp; an empty one would silently mean "everything".
        assertThrows(IllegalArgumentException.class, () -> FsMetaDaemonClient.Query.changed(""));
        assertThrows(IllegalArgumentException.class, () -> FsMetaDaemonClient.Query.changed("1".repeat(65)));
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                FsMetaDaemonClient.Query.Command.MATCH, "a".repeat(4097), "", 0, 0,
                List.of(), List.of(), false, false));
        // A from/to is reconcile's, an include/exclude pair is reconcile's, and paths_only is match/find's.
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                FsMetaDaemonClient.Query.Command.MATCH, "*.java", "", 3, 0,
                List.of(), List.of(), false, false));
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                FsMetaDaemonClient.Query.Command.MATCH, "*.java", "", 0, 0,
                List.of("src/**"), List.of(), false, false));
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                FsMetaDaemonClient.Query.Command.CHANGED, "*.java", "1h", 0, 0,
                List.of(), List.of(), false, false));
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                FsMetaDaemonClient.Query.Command.RECONCILE, "", "1h", 0, 0,
                List.of(), List.of(), false, false));
        assertThrows(IllegalArgumentException.class, () -> new FsMetaDaemonClient.Query(
                FsMetaDaemonClient.Query.Command.RECONCILE, "", "", 0, 0,
                List.of(), List.of(), false, true));
        // A generation is a u64 on the wire, so a negative one is a mistake rather than a huge range.
        assertThrows(IllegalArgumentException.class, () -> FsMetaDaemonClient.Query.reconcile(-1, 0,
                List.of(), List.of()));

        // Exactly at the caps is legal; the cap is a wire limit, not an invitation to trim silently.
        FsMetaDaemonClient.Query.changed("1".repeat(64));
        new FsMetaDaemonClient.Query(FsMetaDaemonClient.Query.Command.MATCH, "a".repeat(4096), "", 0, 0,
                List.of(), List.of(), false, false);
    }

    /**
     * Connect once to a fake daemon that announces {@code serverProtocol}, and return the first {@code frames}
     * frames the client writes after its own {@code HELLO}. The connector lets each test exercise a different
     * public {@code connect} overload while sharing the handshake.
     */
    private static List<Frame> connectAndCapture(int serverProtocol, Connector connector, int frames)
            throws Exception {
        try (FakeServer server = FakeServer.start()) {
            List<Frame> sent = new ArrayList<>();
            AtomicReference<Throwable> serverFailure = new AtomicReference<>();
            Thread peer = new Thread(() -> {
                try (SocketChannel channel = server.accept()) {
                    assertEquals(0x01, readFrame(channel).kind);
                    writeFrame(channel, 0x01, helloPayload(serverProtocol, 6));
                    for (int i = 0; i < frames; i++) sent.add(readFrame(channel));
                } catch (Throwable failure) {
                    serverFailure.set(failure);
                }
            });
            peer.start();

            FsMetaDaemonClient client = connector.connect(server.path);
            try (client) {
                assertEquals(6, client.serverGeneration());
            }
            peer.join(5000);
            if (serverFailure.get() != null) throw new AssertionError(serverFailure.get());
            assertEquals(frames, sent.size());
            return List.copyOf(sent);
        } catch (UnsupportedOperationException | IOException unsupported) {
            Assumptions.abort("Unix domain sockets are unavailable on this host: " + unsupported.getMessage());
            return List.of(); // unreachable: abort throws
        }
    }

    @FunctionalInterface
    private interface Connector {
        FsMetaDaemonClient connect(Path socket) throws IOException;
    }

    /** Decode the fixed prefix and both strings, and prove the frame is exactly as long as it declares. */
    private static void assertClientInfo(Frame frame, long pid, String name, String version) {
        assertEquals(0x16, frame.kind());
        ByteBuffer payload = little(frame.payload());
        assertEquals(pid, Integer.toUnsignedLong(payload.getInt()));
        int nameLength = Short.toUnsignedInt(payload.getShort());
        byte[] nameBytes = new byte[nameLength];
        payload.get(nameBytes);
        assertEquals(name, new String(nameBytes, StandardCharsets.UTF_8));
        int versionLength = Short.toUnsignedInt(payload.getShort());
        byte[] versionBytes = new byte[versionLength];
        payload.get(versionBytes);
        assertEquals(version, new String(versionBytes, StandardCharsets.UTF_8));
        assertFalse(payload.hasRemaining());
        assertEquals(6 + nameLength + 2 + versionLength, frame.payload().length);
        assertEquals(name.getBytes(StandardCharsets.UTF_8).length, nameLength);
        assertEquals(version.getBytes(StandardCharsets.UTF_8).length, versionLength);
    }

    /** The exact {@code QUERY} payload a {@code match}/{@code find} must put on the wire. */
    private static byte[] matchQueryPayload(String pattern, String since, int flags) {
        byte[] patternBytes = pattern.getBytes(StandardCharsets.UTF_8);
        byte[] sinceBytes = since.getBytes(StandardCharsets.UTF_8);
        ByteBuffer payload = ByteBuffer.allocate(24 + patternBytes.length + sinceBytes.length)
                .order(ByteOrder.LITTLE_ENDIAN);
        payload.put((byte) 0); // match
        payload.put((byte) flags);
        payload.putShort((short) patternBytes.length);
        payload.putShort((short) sinceBytes.length);
        payload.putShort((short) 0);
        payload.putLong(0);
        payload.putLong(0);
        payload.put(patternBytes);
        payload.put(sinceBytes);
        return payload.array();
    }

    /** The exact {@code QUERY} payload a {@code reconcile} must put on the wire: header, include and exclude lists. */
    private static byte[] reconcileQueryPayload(long from, long to, List<String> include, List<String> exclude) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        ByteBuffer head = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN);
        head.put((byte) 2); // reconcile
        head.put((byte) 0);
        head.putShort((short) 0);
        head.putShort((short) 0);
        head.putShort((short) 0);
        head.putLong(from);
        head.putLong(to);
        out.writeBytes(head.array());
        writePatternList(out, include);
        writePatternList(out, exclude);
        return out.toByteArray();
    }

    private static void writePatternList(ByteArrayOutputStream out, List<String> patterns) {
        ByteBuffer count = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN);
        count.putShort((short) patterns.size());
        out.writeBytes(count.array());
        for (String pattern : patterns) {
            byte[] bytes = pattern.getBytes(StandardCharsets.UTF_8);
            ByteBuffer length = ByteBuffer.allocate(2).order(ByteOrder.LITTLE_ENDIAN);
            length.putShort((short) bytes.length);
            out.writeBytes(length.array());
            out.writeBytes(bytes);
        }
    }

    private static byte[] endPayload(long count, long added, long changed, long deleted, long generation) {
        ByteBuffer payload = ByteBuffer.allocate(40).order(ByteOrder.LITTLE_ENDIAN);
        payload.putLong(count);
        payload.putLong(added);
        payload.putLong(changed);
        payload.putLong(deleted);
        payload.putLong(generation);
        return payload.array();
    }

    /** One {@code QUERY_ENTRY}: the 64-byte entry's identity fields, then the name. */
    private static byte[] queryEntry(String name, int flags, long sizeBytes, long contentHash, long nameHash) {
        byte[] bytes = name.getBytes(StandardCharsets.UTF_8);
        ByteBuffer payload = ByteBuffer.allocate(64 + bytes.length).order(ByteOrder.LITTLE_ENDIAN);
        payload.position(8);
        payload.putLong(sizeBytes);
        payload.putLong(contentHash);
        payload.putLong(nameHash);
        payload.position(40);
        payload.putInt(bytes.length);
        payload.putInt(flags);
        payload.position(64);
        payload.put(bytes);
        return payload.array();
    }

    private static byte[] helloPayload(long generation) {
        return helloPayload(0x0107, generation);
    }

    private static byte[] helloPayload(int protocol, long generation) {
        ByteBuffer payload = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN);
        payload.putShort((short) protocol);
        payload.putShort((short) 64);
        payload.put((byte) 0);
        payload.put((byte) 0); // server
        payload.put((byte) 0);
        payload.put((byte) 0);
        payload.putLong(generation);
        payload.putLong(1 << 20);
        return payload.array();
    }

    private static byte[] entry(String name, int flags) {
        byte[] bytes = name.getBytes(StandardCharsets.UTF_8);
        ByteBuffer payload = ByteBuffer.allocate(64 + bytes.length).order(ByteOrder.LITTLE_ENDIAN);
        payload.position(40);
        payload.putInt(bytes.length);
        payload.putInt(flags);
        payload.position(64);
        payload.put(bytes);
        return payload.array();
    }

    private record Frame(int kind, byte[] payload) {
    }

    private static Frame readFrame(SocketChannel channel) throws IOException {
        ByteBuffer header = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN);
        readFully(channel, header);
        int kind = Short.toUnsignedInt(header.getShort());
        header.getShort();
        int length = header.getInt();
        ByteBuffer payload = ByteBuffer.allocate(length);
        readFully(channel, payload);
        return new Frame(kind, payload.array());
    }

    private static void readFully(SocketChannel channel, ByteBuffer buffer) throws IOException {
        while (buffer.hasRemaining()) {
            if (channel.read(buffer) < 0) throw new EOFException("peer closed");
        }
        buffer.flip();
    }

    private static void writeFrame(SocketChannel channel, int kind, byte[] payload) throws IOException {
        ByteBuffer frame = ByteBuffer.allocate(8 + payload.length).order(ByteOrder.LITTLE_ENDIAN);
        frame.putShort((short) kind);
        frame.putShort((short) 0);
        frame.putInt(payload.length);
        frame.put(payload);
        frame.flip();
        while (frame.hasRemaining()) channel.write(frame);
    }

    private static ByteBuffer little(byte[] bytes) {
        return ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
    }

    private static final class FakeServer implements AutoCloseable {
        private final Path directory;
        private final Path path;
        private final ServerSocketChannel server;

        private FakeServer(Path directory, Path path, ServerSocketChannel server) {
            this.directory = directory;
            this.path = path;
            this.server = server;
        }

        static FakeServer start() throws IOException {
            Path directory = Files.createTempDirectory("fsmeta-daemon-client-");
            Path path = directory.resolve("root.sock");
            ServerSocketChannel server = ServerSocketChannel.open(StandardProtocolFamily.UNIX);
            server.bind(UnixDomainSocketAddress.of(path));
            return new FakeServer(directory, path, server);
        }

        SocketChannel accept() throws IOException {
            return server.accept();
        }

        @Override
        public void close() throws IOException {
            server.close();
            Files.deleteIfExists(path);
            Files.deleteIfExists(directory);
        }
    }
}
