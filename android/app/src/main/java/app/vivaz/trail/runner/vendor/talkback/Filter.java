/*
 * Copyright (C) 2017 The Android Open Source Project
 *
 * Licensed under the Apache License, Version 2.0 (the "License"); you may not
 * use this file except in compliance with the License. You may obtain a copy of
 * the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
 * WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
 * License for the specific language governing permissions and limitations under
 * the License.
 */

// Vendored from TalkBack (https://github.com/google/talkback), Apache-2.0.
// Origin: utils/.../Filter.java. Trail changes: reduced to the abstract accept(T)
//   — the and/or/node(Predicate) combinators are not reachable from shouldFocusNode.
package app.vivaz.trail.runner.vendor.talkback;

/** Filters objects of type T. */
public abstract class Filter<T> {
  /**
   * Returns whether the specified object matches the filter.
   *
   * @param obj The object to filter.
   * @return {@code true} if the object is accepted.
   */
  public abstract boolean accept(T obj);
}
