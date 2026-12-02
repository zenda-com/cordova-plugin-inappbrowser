/*
 *
 * Licensed to the Apache Software Foundation (ASF) under one
 * or more contributor license agreements.  See the NOTICE file
 * distributed with this work for additional information
 * regarding copyright ownership.  The ASF licenses this file
 * to you under the Apache License, Version 2.0 (the
 * "License"); you may not use this file except in compliance
 * with the License.  You may obtain a copy of the License at
 *
 *   http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing,
 * software distributed under the License is distributed on an
 * "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
 * KIND, either express or implied.  See the License for the
 * specific language governing permissions and limitations
 * under the License.
 *
 */

(function () {
    const exec = require('cordova/exec');

    /**
     * Removes everything in-app browser pages stored (cookies, localStorage,
     * IndexedDB, cache). The app's own web view keeps its data.
     * See README.md, section "cordova.InAppBrowser.clearBrowserData".
     *
     * @param {function(Object)} [success] receives the platform result object
     * @param {function(string)} [error] receives an error message
     */
    module.exports = function (success, error) {
        exec(success, error, 'InAppBrowser', 'clearBrowserData', []);
    };
})();
