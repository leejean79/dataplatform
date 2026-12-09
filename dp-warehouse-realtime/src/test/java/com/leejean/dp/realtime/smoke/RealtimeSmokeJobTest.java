package com.leejean.dp.realtime.smoke;

import org.junit.jupiter.api.Test;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;

class RealtimeSmokeJobTest {

    @Test
    void parsesIntegerMessages() {
        assertEquals(1, RealtimeSmokeJob.parseMessage("1"));
        assertEquals(-23, RealtimeSmokeJob.parseMessage(" -23 "));
    }

    @Test
    void dropsNonIntegerMessages() {
        assertNull(RealtimeSmokeJob.parseMessage("not-an-integer"));
        assertNull(RealtimeSmokeJob.parseMessage(""));
        assertNull(RealtimeSmokeJob.parseMessage(null));
    }
}
