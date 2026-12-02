package com.pvd.scwcontrolroom

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.doubleClick
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performTouchInput
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.pvd.scwcontrolroom.kit.ApiResponse
import com.pvd.scwcontrolroom.ui.ProblemBanner
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.annotation.Config

/** A double tap on an error shows Scaleway's raw answer. */
@RunWith(AndroidJUnit4::class)
@Config(sdk = [36])
class ProblemBannerTest {
    @get:Rule val compose = createComposeRule()

    @Test fun doubleTapShowsTheRawAnswer() {
        val response = ApiResponse("GET", "https://example.cockpit/prometheus/api/v1/label/__name__/values", 502, "upstream connect error")
        compose.setContent { ProblemBanner("HTTP 502: upstream connect error", response) }
        compose.onNodeWithText("HTTP 502: upstream connect error").performTouchInput { doubleClick() }
        compose.onNodeWithText("Scaleway's answer").assertIsDisplayed()
        compose.onNodeWithText("GET https://example.cockpit/prometheus/api/v1/label/__name__/values").assertIsDisplayed()
        compose.onNodeWithText("upstream connect error").assertIsDisplayed()
    }
}
