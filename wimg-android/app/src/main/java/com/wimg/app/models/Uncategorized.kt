package com.wimg.app.models

import kotlinx.serialization.Serializable

/** Uncategorised spending of one merchant (wimg_get_uncategorized). Giving [id] a category sorts the group. */
@Serializable
data class UncatGroup(
    val key: String,
    val title: String,
    val count: Int,
    val total: Double,
    val id: String,
)
