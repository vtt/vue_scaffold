<template>
  <div v-if="visible && scaffold" @mousedown="disable_double_click" @touchstart.stop="swipe_touchstart" @touchmove.stop="swipe_touchmove" @touchend.stop="swipe_touchend" class="vs-view" :class="vs_class" ref="scaffold">
    <!-- title, search, and the phone bar (select all, sort): pinned at the top of the
         page's list (or of its pop-out window) on phones, so its menu stays at hand
         while the cards scroll; a list docked in a row scrolls along with it -->
    <div class="vs-list-top" :class="{ 'vs-list-top-pinned': level == 0 || popped }">
      <!-- (the selection count: beside the search; a list without controls keeps it here) -->
      <div v-if="notitle == false && !(popped && !changes_pending && (nocontrols == false || Object.keys(marks).length == 0))" @dblclick.prevent.stop="row_contextmenu(null, $event)" @contextmenu.prevent.stop="row_contextmenu(null, $event)" class="vs-header">
        <h2 class="title"><template v-if="!popped">{{ scaffold.config.label }}</template><span v-if="nocontrols && Object.keys(marks).length > 0" style="font-size:0.65em"> ({{  Object.keys(marks).length + ' ' + $i18n.translate('scaffold', 'texts.selected', 'selected') }}) <i @click="mark_clear" class="fas fa-times-circle vs-icon-event" style="font-size:0.75em"></i></span></h2>
        <span v-if="changes_pending" @click.stop="live_reload" class="tag is-warning is-light vs-changes-pending">{{ $i18n.translate('scaffold', 'texts.list_changed', 'List changed — click to refresh') }}</span>
        <button v-if="!popped" class="vs-actions-button" :title="scaffold.config.contextmenu_label || scaffold.config.label" @dblclick.stop="" @click.stop="row_contextmenu(null, $event)"><i class="fas fa-ellipsis-v"></i></button>
        <button v-if="level > 0 && vs_window && !popped" class="vs-popout fas fa-external-link-alt" :title="$i18n.translate('scaffold', 'buttons.popout', 'Pop out')" @contextmenu.prevent.stop="" @click="vs_window.popout()"></button>
        <button class="vs-close" v-if="level > 0 && !popped" :title="$i18n.translate('scaffold', 'buttons.close', 'Close')" @contextmenu.prevent.stop="" @click="$emit('close', $event)"></button>
      </div>
      <div v-if="nocontrols == false" @dblclick.prevent.stop="row_contextmenu(null, $event)" @contextmenu.prevent.stop="row_contextmenu(null, $event)" class="vs-controls">
        <div @dblclick.prevent.stop="" @contextmenu.stop="" class="vs-controls-search">
          <div class="field has-addons">
            <div v-if="'recycle' in scaffold.config" class="control">
              <button @click="toggle_recyclebin" :disabled="scaffold.config.recycle.empty" :class="{ 'is-focused': recyclebin_open }" class="button is-small fas fa-recycle"></button>
            </div>
            <div v-if="scaffold.config.search.text.length > 0" class="control has-icons-left has-icons-right vs-search-text">
              <input v-model="searching.text" @input="search_debounce" :placeholder="$i18n.translate('scaffold', 'texts.text_search', 'Text search')" type="text" class="input is-small">
              <span @click="search_text_reset(true, $event)" :class="searching.text.length == 0 ? '' : 'vs-icon-event'" class="icon is-small is-left">
                <i class="fas" :class="(searching.text.length == 0) ? 'fa-search' : 'fa-arrow-left'" :style="{ color: (searching.text.length == 0) ? '#dbdbdb' : '#4a4a4a' }"></i>
              </span>
              <span @click="toggle_search" class="vs-icon-event icon is-small is-right">
                <i class="fas" :class="searching.visible ? 'fa-chevron-up' : ' fa-chevron-down'"></i>
              </span>
            </div>
          </div>
          <span v-if="Object.keys(marks).length > 0" class="vs-selection-count">{{ Object.keys(marks).length + ' ' + $i18n.translate('scaffold', 'texts.selected', 'selected') }} <i @click="mark_clear" :title="$i18n.translate('scaffold', 'buttons.clear', 'Clear')" class="fas fa-times-circle vs-icon-event"></i></span>
        </div>
        <div @dblclick.prevent.stop="" @contextmenu.stop="" class="vs-pagination vs-pagination-top">
          <div class="field has-addons">
            <div class="control">
              <button class="button is-small fas fa-fast-backward" :disabled="scaffold.pagination.page <= 1" @click="goto(0, $event)"></button>
            </div>
            <div class="control">
              <button class="button is-small fas fa-backward" :disabled="scaffold.pagination.page <= 1" @click="goto(scaffold.pagination.page - 1, $event)"></button>
            </div>
            <div v-if="$util.shared.screen.width > 550" class="control">
              <div :class="pagination_page_options.length == 1 ? 'disabled' : ''" class="select is-small">
                <select :disabled="pagination_page_options.length == 1" v-model.number="scaffold.pagination.page" @change="goto(scaffold.pagination.page, $event)">
                  <option :selected="option.value == scaffold.pagination.page" :value="option.value" v-for="option in pagination_page_options" :key="option.value">{{ option.text }}</option>
                </select>
              </div>
            </div>
            <div class="control">
              <button class="button is-small fas fa-forward" :disabled="scaffold.pagination.total / scaffold.pagination.size <= scaffold.pagination.page" @click="goto(scaffold.pagination.page + 1, $event)"></button>
            </div>
            <div class="control">
              <button class="button is-small fas fa-fast-forward" :disabled="scaffold.pagination.estimated || scaffold.pagination.total / scaffold.pagination.size <= scaffold.pagination.page" @click="goto(-1, $event)"></button>
            </div>
            <div v-if="$util.shared.screen.width > 550" class="control">
              <div class="select is-small">
                <select class="vs-pagination-size" v-model.number="scaffold.pagination.size" @change="goto(scaffold.pagination.page, $event)">
                  <option v-for="option in pagination_size_options" :key="option">{{ option }}</option>
                </select>
              </div>
            </div>
          </div>
        </div>
      </div>
      <div v-if="scaffold.items.length > 0" class="vs-mobile-bar">
        <label v-if="scaffold.config.actions.mark.enabled" class="vs-mobile-markall">
          <input :indeterminate.prop="markall_indeterminate_state" :checked="markall_checked_state" @click="mark_all" type="checkbox">
          {{ $i18n.translate('scaffold', 'texts.select_all', 'Select all') }}
        </label>
        <span v-else></span>
        <div v-if="sortable_columns.length > 0" class="vs-mobile-sort">
          <a class="vs-sort-menu-link" :title="$i18n.translate('scaffold', 'sorting.menu', 'Sort...')" @click.prevent.stop="sort_contextmenu($event)">{{ $i18n.translate('scaffold', 'texts.sort_by', 'Sort by') }}<span v-if="sort_keys.length > 1" class="vs-sort-more">(+{{ sort_keys.length - 1 }})</span><i class="fas fa-caret-down"></i></a>
          <div class="select is-small">
            <select :value="current_sort.col" @change="sort_by($event.target.value, 'sort-down', $event)">
              <option v-if="!sortable_columns.includes(current_sort.col)" :value="current_sort.col" disabled>{{ (scaffold.config.columns[current_sort.col] || {}).label || '-' }}</option>
              <option v-for="col in sortable_columns" :value="col" :key="'sort_' + col">{{ scaffold.config.columns[col].label }}</option>
            </select>
          </div>
          <button class="button is-small" :disabled="!current_sort.col" :title="current_sort.dir == 'sort-up' ? 'Z-A' : 'A-Z'" @click="sort_by(current_sort.col, current_sort.dir == 'sort-up' ? 'sort-down' : 'sort-up', $event)">
            <i class="fas" :class="current_sort.dir == 'sort-up' ? 'fa-sort-amount-down' : 'fa-sort-amount-down-alt'"></i>
          </button>
        </div>
      </div>
    </div>
    <div class="vs-table-header">
      <div v-if="searching.visible" @contextmenu.stop="" :class="level % 2 == 1 ? 'vs-even' : 'vs-odd'" class="vs-search vs-view">
        <div class="vs-header">
          <h2 class="title is-4">{{ $i18n.translate('scaffold', 'texts.advanced_search', 'Advanced search') }}</h2>
          <button class="vs-close" @click="searching.visible = false"></button>
        </div>
        <div class="vs-panel">
          <template v-for="col in search_columns" :key="col">
            <div v-if="col in searching.columns" class="field is-horizontal" :class="'vs-search-' + col">
              <div class="field-label is-normal">
                <label class="label">{{ scaffold.config.columns[col].label }}</label>
              </div>
              <div class="field-body">
                <div class="field is-grouped">
                  <div class="control vs-search_operator">
                    <div class="select is-fullwidth">
                      <select v-model="searching.columns[col].operator" @change="search_operator_changed(col)" :aria-label="scaffold.config.columns[col].label">
                        <option v-for="op in searching.operators[col]" :value="op.value" :key="op.label">{{ op.label }}</option>
                      </select>
                    </div>
                  </div>
                  <div class="field is-grouped is-grouped-multiline">
                    <div v-if="search_kind(col) != 'none'" class="control">
                      <div v-if="search_kind(col) == 'checkbox'" class="select is-fullwidth">
                        <select v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0">
                          <option value="">{{ $i18n.translate('scaffold', 'select.placeholder', '- select -') }}</option>
                          <option value="true">{{ $i18n.translate('scaffold', 'texts.true', 'True') }}</option>
                          <option value="false">{{ $i18n.translate('scaffold', 'texts.false', 'False') }}</option>
                        </select>
                      </div>
                      <div v-else-if="search_kind(col) == 'select'" class="select is-fullwidth">
                        <select v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0">
                          <option value="">{{ $i18n.translate('scaffold', 'select.placeholder', '- select -') }}</option>
                          <option v-for="choice in search_choices(col)" :value="choice[0]" :key="choice[0]">{{ choice[1] }}</option>
                        </select>
                      </div>
                      <vs-duration v-else-if="search_kind(col) == 'duration'" v-model="searching.columns[col].value1"></vs-duration>
                      <input v-else-if="search_kind(col) == 'date'" v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="date">
                      <input v-else-if="search_kind(col) == 'datetime'" v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="datetime-local">
                      <input v-else-if="search_kind(col) == 'time'" v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="time">
                      <input v-else v-model="searching.columns[col].value1" @keyup.enter="search" :disabled="['', 'is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" :type="search_kind(col) == 'number' ? 'number' : 'text'">
                    </div>
                    <div v-if="['between', 'range_overlaps', 'file_size_between'].includes(searching.columns[col].operator)" class="control">
                      <vs-duration v-if="search_kind(col) == 'duration'" v-model="searching.columns[col].value2"></vs-duration>
                      <input v-else-if="search_kind(col) == 'date'" v-model="searching.columns[col].value2" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="date">
                      <input v-else-if="search_kind(col) == 'datetime'" v-model="searching.columns[col].value2" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="datetime-local">
                      <input v-else-if="search_kind(col) == 'time'" v-model="searching.columns[col].value2" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="time">
                      <input v-else v-model="searching.columns[col].value2" @keyup.enter="search" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" :type="search_kind(col) == 'number' ? 'number' : 'text'">
                    </div>
                    <div v-if="search_unit(col)" class="control">
                      <div class="select">
                        <select v-model="searching.columns[col].unit" :aria-label="$i18n.translate('scaffold', 'search.file_size_unit', 'Unit')">
                          <option v-for="u in size_units" :value="u" :key="u">{{ u }}</option>
                        </select>
                      </div>
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </template>
          <div v-if="search_optional_columns.length > 0">
            <h4 class="is-size-5">{{ $i18n.translate('scaffold', 'texts.further_options', 'Further options') }} (<a @click="searching.optional = !searching.optional">{{ searching.optional ? $i18n.translate('scaffold', 'buttons.hide', 'Hide') : $i18n.translate('scaffold', 'buttons.show', 'Show') }}</a>)</h4>
            <div v-if="searching.optional">
              <div v-for="col in search_optional_columns" class="field is-horizontal" :class="'vs-search-' + col" :key="'search_optional_columns_' + col">
                <div class="field-label is-normal">
                  <label class="label">{{ scaffold.config.columns[col].label }}</label>
                </div>
                <div class="field-body">
                  <div class="field is-grouped">
                    <div class="control vs-search_operator">
                      <div class="select is-fullwidth">
                        <select v-model="searching.columns[col].operator" @change="search_operator_changed(col)" :aria-label="scaffold.config.columns[col].label">
                          <option v-for="op in searching.operators[col]" :value="op.value" :key="'search_operator_' + col + '_' + op.value">{{ op.label }}</option>
                        </select>
                      </div>
                    </div>
                    <div class="field is-grouped is-grouped-multiline">
                      <div v-if="search_kind(col) != 'none'" class="control">
                        <div v-if="search_kind(col) == 'checkbox'" class="select is-fullwidth">
                          <select v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0">
                            <option value="">{{ $i18n.translate('scaffold', 'select.placeholder', '- select -') }}</option>
                            <option value="true">{{ $i18n.translate('scaffold', 'texts.true', 'True') }}</option>
                            <option value="false">{{ $i18n.translate('scaffold', 'texts.false', 'False') }}</option>
                          </select>
                        </div>
                        <div v-else-if="search_kind(col) == 'select'" class="select is-fullwidth">
                          <select v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0">
                            <option value="">{{ $i18n.translate('scaffold', 'select.placeholder', '- select -') }}</option>
                            <option v-for="choice in search_choices(col)" :value="choice[0]" :key="'search_select_option_' + choice[0]">{{ choice[1] }}</option>
                          </select>
                        </div>
                        <vs-duration v-else-if="search_kind(col) == 'duration'" v-model="searching.columns[col].value1"></vs-duration>
                        <input v-else-if="search_kind(col) == 'date'" v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="date">
                        <input v-else-if="search_kind(col) == 'datetime'" v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="datetime-local">
                        <input v-else-if="search_kind(col) == 'time'" v-model="searching.columns[col].value1" :disabled="['is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="time">
                        <input v-else v-model="searching.columns[col].value1" @keyup.enter="search" :disabled="['', 'is_null', 'is_not_null'].indexOf(searching.columns[col].operator) >= 0" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" :type="search_kind(col) == 'number' ? 'number' : 'text'">
                      </div>
                      <div v-if="['between', 'range_overlaps', 'file_size_between'].includes(searching.columns[col].operator)" class="control">
                        <vs-duration v-if="search_kind(col) == 'duration'" v-model="searching.columns[col].value2"></vs-duration>
                        <input v-else-if="search_kind(col) == 'date'" v-model="searching.columns[col].value2" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="date">
                        <input v-else-if="search_kind(col) == 'datetime'" v-model="searching.columns[col].value2" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="datetime-local">
                        <input v-else-if="search_kind(col) == 'time'" v-model="searching.columns[col].value2" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" type="time">
                        <input v-else v-model="searching.columns[col].value2" @keyup.enter="search" class="input" autocorrect="off" autocapitalize="off" autocomplete="off" spellcheck="false" :type="search_kind(col) == 'number' ? 'number' : 'text'">
                      </div>
                      <div v-if="search_unit(col)" class="control">
                        <div class="select">
                          <select v-model="searching.columns[col].unit" :aria-label="$i18n.translate('scaffold', 'search.file_size_unit', 'Unit')">
                            <option v-for="u in size_units" :value="u" :key="u">{{ u }}</option>
                          </select>
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
        <div class="vs-buttons">
          <button class="button is-link" @click="search">{{ $i18n.translate('scaffold', 'buttons.search', 'Search') }}</button>
          <button class="button is-danger" @click="search_reset(true, $event)">{{ $i18n.translate('scaffold', 'buttons.reset', 'Reset') }}</button>
          <button class="button" @click="searching.visible = false">{{ $i18n.translate('scaffold', 'buttons.close', 'Close') }}</button>
        </div>
      </div>
      <!-- the recycle bin, docked here (or popped out: a window, like a nested list) -->
      <div v-if="recyclebin.visible" v-show="!recyclebin.hidden" :class="level % 2 == 1 ? 'vs-even' : 'vs-odd'" class="vs-recyclebin vs-view" :data-vs-nest="nest_cell(recyclebin_id)"></div>
    </div>
    <div class="vs-table-container">
      <table @dblclick.prevent.stop="row_contextmenu(null, $event)" @contextmenu.prevent.stop="row_contextmenu(null, $event)">
        <thead ref="header" @dblclick.prevent.stop="row_contextmenu(null, $event)" @contextmenu.prevent.stop="row_contextmenu(null, $event)">
          <tr class="vs-table-header">
            <th v-if="scaffold.config.actions.mark.enabled" @contextmenu.prevent.stop="mark_contextmenu($event)" @dblclick.prevent.stop="" @click="mark_toggle" class="vs-mark"><input :indeterminate.prop="markall_indeterminate_state" :checked="markall_checked_state" @click="mark_all" type="checkbox"></th>
            <th :style="scaffold.config.columns[col].style" :class="['vs-th-' + col, scaffold.config.columns[col].sortable == null ? 'vs-sort-disabled' : '', scaffold.config.columns[col].css_class, scaffold.config.columns[col]._highlight_ ? 'vs-highlight-light' : '', image_columns.includes(col) ? 'vs-image' : '']" v-for="(col,col_index) in visible_columns" @contextmenu.prevent.stop="column_contextmenu(col, $event)" @touchstart.stop="sort(col, $event, true)" @click.prevent.stop="sort(col, $event)" :key="'th_' + col_index" :title="scaffold.config.columns[col].list_label != null ? scaffold.config.columns[col].label : null">
              <div class="has-icons-right">
                <label>{{ scaffold.config.columns[col].list_label != null ? scaffold.config.columns[col].list_label : scaffold.config.columns[col].label }}</label>
                <span class="icon is-small is-right">
                  <i class="fas" :class="sort_css_class(col)"></i>
                </span>
              </div>
            </th>
            <th class="vs-row-menu"></th>
          </tr>
        </thead>
        <tbody>
          <tr v-if="!searching.visible && search_params.length > 0" class="vs-row vs-empty">
            <td :colspan="visible_columns.length + 2" style="position:relative">
              <a style="position:absolute;left:0.25rem;top:50%;transform:translateY(-50%)" @click="search_reset(true, $event)">{{ $i18n.translate('scaffold', 'buttons.reset', 'Reset') }}</a>
              <div v-for="params in search_params" :key="'search_params_' + params"><b>{{ params['label'] }}</b> {{ params['operator'] }}{{ params['value1'] ? " '" + params['value1'] + "'" : ''}}{{ params['value2'] ? (" & '" + params['value2'] + "'") : '' }}</div>
            </td>
          </tr>
          <tr v-if="panel" class="vs-row vs-panel" ref="tr_panel">
            <td class="vs-nesting" :data-vs-nest="nest_cell(null)" :colspan="visible_columns.length + 2"></td>
          </tr>
          <template v-for="item in items" :key="'item_' + item.id">
            <tr :style="{ display: !item['_panel_'] || item['_panel_'].nesting ? '' : 'none'}" :class="[item._highlight_ ? 'vs-highlight' : '', item._mark_ ? 'vs-marked' : '', item._deleted_ ? 'vs-deleted' : '']" class="vs-row" @dblclick.prevent.stop="row_contextmenu(item, $event)" @contextmenu.prevent.stop="row_contextmenu(item, $event)" :ref="'tr_item_' + item.id">
              <td v-if="scaffold.config.actions.mark.enabled" class="vs-mark"><input @click="mark(item)" @dblclick.prevent.stop="" :disabled="item._mark_ == undefined" :checked="item._mark_" type="checkbox"></td>
              <td :class="['vs-td-' + col, scaffold.config.columns[col].css_class, item[col].value == null && !image_columns.includes(col) ? 'vs-center' : '', wide_columns.includes(col) ? 'vs-wide' : '', (item[col].value == null || item[col].value === '') && !item[col].html && !image_columns.includes(col) ? 'vs-blank' : '', image_columns.includes(col) ? 'vs-image' : '']" :style="item[col].style" :data-label="scaffold.config.columns[col].label" v-for="(col,col_index) in visible_columns" :key="'td_item_' + item.id + '_' + col_index">
                <template v-if="item[col].html">
                  <div v-html="safe_html(item[col].html)"></div>
                </template>
                <template v-else-if="item[col].tooltip">
                  <template v-if="scaffold.config.columns[col].association">
                    <a v-if="typeof(item[col].link) == 'string'" @click.prevent="association(item, col, $event)" v-html="safe_html(item[col].link)"></a>
                    <a v-else @click.prevent="association(item, col, $event)">{{ item[col].value }}</a>
                  </template>
                  <span v-else class="vs-tooltip-target" @mouseover="tooltip_start(item[col].tooltip, $event)" @mouseleave="tooltip_stop">{{ item[col].value }}</span>
                </template>
                <template v-else-if="scaffold.config.columns[col].association">
                  <a v-if="typeof(item[col].link) == 'string'" @click.prevent="association(item, col, $event)" v-html="safe_html(item[col].link)"></a>
                  <a v-else-if="item[col].link" @click.prevent="association(item, col, $event)">{{ item[col].value }}</a>
                  <span v-else-if="item[col].html_safe" v-html="safe_html(item[col].value)"></span>
                  <span v-else-if="item[col].value != null">{{ item[col].value }}</span>
                  <span v-else>-</span>
                </template>
                <template v-else>
                  <vs-output :data="item[col]" :options="scaffold.config.columns[col].options" :ui="scaffold.config.columns[col].ui"></vs-output>
                </template>
              </td>
              <td class="vs-row-menu"><button class="vs-actions-button" @dblclick.stop="" @click.stop="row_contextmenu(item, $event)"><i class="fas fa-ellipsis-v"></i></button></td>
            </tr>
            <tr v-if="item._panel_" class="vs-row vs-panel" :ref="'tr_panel_' + item.id">
              <td class="vs-nesting" :data-vs-nest="nest_cell(item.id)" :colspan="visible_columns.length + 2"></td>
            </tr>
            <tr v-else-if="item._scaffold_" v-show="!item._hidden_" class="vs-row vs-scaffold" :ref="'tr_scaffold_' + item.id">
              <td class="vs-nesting" :data-vs-nest="nest_cell(item.id)" :colspan="visible_columns.length + 2"></td>
            </tr>
          </template>
          <tr v-if="scaffold.items.length == 0" class="vs-row vs-empty">
            <td :colspan="visible_columns.length + 2">{{ $i18n.translate('scaffold', 'texts.nothing', 'Nothing') }}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <div @contextmenu.prevent.stop="row_contextmenu(null, $event)" class="vs-footer">
      <div class="vs-pagination vs-pagination-bottom">
        <div class="field has-addons">
          <div v-if="level > 0 && !popped" class="control">
            <button class="button vs-close-footer is-small fas fa-times" @click="$emit('close', $event)"></button>
          </div>
          <div class="control">
            <button class="button is-small fas fa-fast-backward" :disabled="scaffold.pagination.page <= 1" @click="goto(0, $event)"></button>
          </div>
          <div class="control">
            <button class="button is-small fas fa-backward" :disabled="scaffold.pagination.page <= 1" @click="goto(scaffold.pagination.page - 1, $event)"></button>
          </div>
          <div class="control">
            <div :class="pagination_page_options.length == 1 ? 'disabled' : ''" class="select is-small">
              <select :disabled="pagination_page_options.length == 1" v-model.number="scaffold.pagination.page" @change="goto(scaffold.pagination.page, $event)">
                <option :selected="option.value == scaffold.pagination.page" :value="option.value" v-for="(option,option_index) in pagination_page_options" :key="'pagination_option_' + option_index">{{ option.text }}</option>
              </select>
            </div>
          </div>
          <div class="control">
            <button class="button is-small fas fa-forward" :disabled="scaffold.pagination.total / scaffold.pagination.size <= scaffold.pagination.page" @click="goto(scaffold.pagination.page + 1, $event)"></button>
          </div>
          <div class="control">
            <button class="button is-small fas fa-fast-forward" :disabled="scaffold.pagination.estimated || scaffold.pagination.total / scaffold.pagination.size <= scaffold.pagination.page" @click="goto(-1, $event)"></button>
          </div>
          <div class="control">
            <div class="select is-small">
              <select class="vs-pagination-size" v-model.number="scaffold.pagination.size" @change="goto(scaffold.pagination.page, $event)">
                <option v-for="option in pagination_size_options" :key="'pagination_size_' + option">{{ option }}</option>
              </select>
            </div>
          </div>
        </div>
      </div>
      <h2 v-if="level > 0" class="title is-5">{{ scaffold.config.label }}<span style="font-size:0.65em">{{ Object.keys(marks).length > 0 ? ' (' + Object.keys(marks).length + ' ' + $i18n.translate('scaffold', 'texts.selected', 'selected') + ')' : ''}}</span></h2>
    </div>
    <!-- nested panels and lists: docked in their row's cell above, or popped out into windows -->
    <template v-for="nest in nests" :key="nest.key">
      <vs-window :to="'[data-vs-nest=\'' + nest_cell(nest.item_id) + '\']'" :popped="nest.popped" :focus="nest.focus || 0" :hidden="!!nest.hidden" :restorable="nest_restorable(nest)" :context="nest.context" @popout="nest_popout(nest)" @restore="nest_restore(nest)" @close="nest_close(nest, $event)">
        <vs-panel v-if="nest.kind == 'panel'" @close="nest_close(nest)" :data="nest.data" :marks="marks" :vsid="vsid" :class="level % 2 == 1 ? 'vs-even' : 'vs-odd'"></vs-panel>
        <vs-scaffold v-else @refresh="nest.item_id == recyclebin_id ? refresh(false) : refresh()" @close="nest_close(nest, $event)" @windows="(count) => nest_windows(nest, count)" @reveal="nest_reveal(nest)" :level="level + 1" :data="nest.data" :parent_label="nest.context"></vs-scaffold>
      </vs-window>
    </template>
    <vs-contextmenu v-if="contextmenu.visible" :data="contextmenu" :vsid="vsid" @close="contextmenu_close"></vs-contextmenu>
    <vs-tooltip v-if="tooltip.visible" :data="tooltip"></vs-tooltip>
  </div>
</template>

<script>
  import { sanitizeHtml } from '../sanitize'
  import VsContextMenu from './VsContextMenu.vue'
  import VsDuration from './VsDuration.vue'
  import VsInput from './VsInput.vue'
  import VsOutput from './VsOutput.vue'
  import VsPanel from './VsPanel.vue'
  import VsTooltip from './VsTooltip.vue'
  import VsWindow from './VsWindow.vue'
  import { legacyParamsSerializer } from '../transport'
  import { FILE_TYPES, SIZE_UNITS, imageOptions } from '../files'
  import { toRaw } from 'vue'
  // a nested panel's or list's identity, kept while it moves between its row and a window
  const nest_keys = new WeakMap();
  let nest_count = 0;
  const RECYCLEBIN = '_recyclebin_' // the recycle bin's place among the nests (no row of the list)
  function nest_key(data) {
    const raw = toRaw(data);
    if (!nest_keys.has(raw)) nest_keys.set(raw, ++nest_count);
    return nest_keys.get(raw);
  }
  export default {
    emits: ['close', 'loaded', 'refresh', 'reveal', 'windows'],
    name: 'vs-scaffold',
    inject: { vs_window: { default: null } }, // when nested: the window it can pop out into (VsWindow)
    components: {
      'vs-contextmenu': VsContextMenu,
      'vs-duration': VsDuration,
      'vs-input': VsInput,
      'vs-output': VsOutput,
      'vs-panel': VsPanel,
      'vs-tooltip': VsTooltip,
      'vs-window': VsWindow
    },
    props: {
      parent_label: { // nested: the record this list belongs to
        type: [String, Number],
        default: null
      },
      data: {
        type: Object,
        default: function () { return {} }
      },
      level: {
        type: Number,
        default: function() { return 0 }
      },
      notitle: {
        type: Boolean,
        default: function() { return false }
      },
      nocontrols: {
        type: Boolean,
        default: function() { return false }
      },
      visible: {
        type: Boolean,
        default: function() { return true }
      },
    },
    data: function () {
      return {
        changes_pending: false,
        windows: [], // nested panels and lists popped out: { kind: 'panel' | 'scaffold', data, item_id }
        vsid: null,
        channel: null,
        contextmenu: {
          show: function(x, y, items, target, on_close) {
            this.on_close = on_close;
            this.items = items;
            this.target = target;
            this.visible = true;
            this.x = x;
            this.y = y;
            this.shown = (this.shown || 0) + 1; // VsContextMenu places itself again
          },
          shown: 0,
          on_close: null,
          items: [],
          target: null,
          visible: false,
          x: 0,
          y: 0
        },
        marks: {},
        panel: null,
        recyclebin: {
          scaffold: null,
          visible: false,
          hidden: false // docked, closed while windows below it are open
        },
        child_counts: {}, // windows open below each nested list, by its nest key (what they report)
        resetting: true,
        scaffold: null,
        searching: {
          text: null,
          columns: null,
          operators: null,
          optional: false,
          visible: false
        },
        sorting: {},
        swipe: {},
        tooltip: {
          components: null,
          text: null,
          fetch: false,
          timer: null,
          visible: false,
          x: null,
          y: null
        }
      }
    },
    watch: {
      // the list above keeps a closed window of this list (hidden) while this one has windows open
      windows_below: function(count) {
        this.$emit('windows', count);
      },
      window_title: {
        immediate: true,
        handler: function(title) { if (this.vs_window) this.vs_window.title = title; }
      },
      vs_window: {
        immediate: true,
        handler: function(win) { if (win) win.menu = (e) => this.row_contextmenu(null, e); } // the list's ⋮ in its window's title bar
      },
      data: function (value) {
        this.windows = []; // another list: its windows go
        this.refresh();
      },
      // receive live change signals for the model this list shows
      'scaffold.config.model': {
        immediate: true,
        handler: function (model) {
          if (this.live_unwatch) this.live_unwatch();
          this.live_unwatch = model ? this.$transport.watch(model) : null;
        }
      }
    },
    unmounted: function() {
      if (this.vs_window) this.vs_window.menu = null;
      this.$http.interceptors.response.eject(this.interceptor);
      window.removeEventListener('vs:signal', this.live_listener);
      if (this.live_unwatch) this.live_unwatch();
      clearTimeout(this.live_timer);
      Object.values(this.row_timers || {}).forEach(clearTimeout);
    },
    created: function() {
      this.search_debounce = this.$util.debounce(() => { this.search() }, 1000);
      this.vsid = Math.random().toString(36).substring(2, 15) + Math.random().toString(36).substring(2, 15) + (new Date().getTime());
      this.live_listener = (e) => this.live_signal(e.detail);
      window.addEventListener('vs:signal', this.live_listener);
      this.interceptor = this.$http.interceptors.response.use((response) => {
        if (this.vsid == response.headers['vs-id']) {
          // unmark
          if (response.data._unmark_) this.marks = {};
          // refresh list
          if (response.data._refresh_) {
            var params = {
              '_nesting_': this.scaffold.nesting,
              '_pagination_': { page: this.scaffold.pagination.page, size: this.scaffold.pagination.size },
              '_searching_': this.scaffold.searching,
              '_sorting_': this.scaffold.sorting
            };
            if (response.data.id) params['id'] = response.data.id;
            this.$http({
              url: this.scaffold.config.route_path,
              headers: { 'vs-id': this.vsid },
              params: params
            }).catch((error) => {});
            if (response.data._refresh_ == 'parent') this.$emit('refresh');
          }
          // refresh row id (eg. from closing nested table or after a row update)
          if (response.data._id_) {
            for (let item of this.scaffold.items) {
              if (item.id == response.data._id_) {
                // (a hidden docked list stays: windows below it are open)
                const keep = (this.keep_nesting && this.keep_nesting[item.id]) || item._hidden_ ? { panel: item._panel_, scaffold: item._scaffold_ } : null;
                if (keep) delete this.keep_nesting[item.id];
                Object.assign(item, response.data.item);
                if (keep) { item._panel_ = keep.panel; item._scaffold_ = keep.scaffold; }
                break;
              }
            }
          }
          // components panel
          if (response.data._panel_ && this.nest_window_focus('panel', response.data._panel_.id == null ? null : response.data._panel_.id, response.data._panel_)) {
            // already in a window: brought to the front instead
          } else if (response.data._panel_ && this.popout_default()) {
            const id = response.data._panel_.id;
            const item = id == null ? null : this.nest_item(id);
            if (id == null || item) this.nest_open('panel', item, response.data._panel_);
          } else if (response.data._panel_) {
            if (response.data._panel_.id == null) {
              this.panel = response.data._panel_;
              this.$nextTick(() => {
                // scroll intoview
                var e = this.$refs['tr_panel'];
                if (e) e.scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'start' });
              });
            } else {
              for (let item of this.scaffold.items) {
                if (item.id == response.data._panel_.id) {
                  item['_panel_'] = response.data._panel_;
                  this.$nextTick(() => {
                    // scroll intoview
                    let e = this.$refs['tr_panel_' + item.id][0];
                    if (e) e.scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'start' });
                  });
                  break;
                }
              }
            }
          }
          // scaffold data
          if (response.data._scaffold_) {
            this.scaffold = response.data._scaffold_;
            this.changes_pending = false;
            for (let sort_col in this.sorting) if (!this.scaffold.sorting[sort_col]) this.sorting[sort_col] = 0;
            if (this.resetting) this.reset();
            else for (let item of this.scaffold.items) if (item.id in this.marks) item._mark_ = true;
            this.$emit('loaded', 'scaffold');
          }
          // exec javascript snippet
          if (response.data._execjs_) this.$nextTick(() => { this.run_execjs(response.data._execjs_) });
        }
        return response;
      }, (error) => {
        if (error.response) {
          let header = this.$i18n.translate('scaffold', 'errors.' + error.response.status.toString() + '_header');
          let body = this.$i18n.translate('scaffold', 'errors.' + error.response.status.toString() + '_body');
          if (header && body) this.$dialog.alert(header, body, 'is-danger');
        } else if (error.request) {
          // client connection error code
          if (error.request.status == 0) this.$dialog.alert(this.$i18n.translate('scaffold', 'errors.connection_header', 'Connection error'), this.$i18n.translate('scaffold', 'errors.connection_body', 'The connection to the server cannot be reached at the moment.  Please check your Internet connection or try again later.'), 'is-danger');
        }
        return Promise.reject(error);
      });
      this.refresh();
    },
    computed: {
      size_units: function() { return SIZE_UNITS },
      // the recycle bin: a nest of its own (docked above the list, or a window)
      recyclebin_id: function() { return RECYCLEBIN },
      recyclebin_open: function() {
        return (this.recyclebin.visible && !this.recyclebin.hidden) || this.windows.some((w) => w.item_id == RECYCLEBIN && !w.hidden);
      },
      // windows open below this list, at any depth: its own, and those below
      // its docked nested lists (they report theirs)
      windows_below: function() {
        return this.windows.length + this.nests.filter((n) => !n.popped).reduce((sum, n) => sum + (this.child_counts[n.key] || 0), 0);
      },
      // file columns shown as their pictures (options.image): a picture, or
      // "no image", never a blank cell
      image_columns: function() {
        const columns = this.scaffold.config.columns;
        return Object.keys(columns).filter((col) => columns[col].ui == 'file' && imageOptions(columns[col].options));
      },
      popped: function() {
        return !!(this.vs_window && this.vs_window.popped);
      },
      window_title: function() {
        return this.scaffold && this.scaffold.config ? this.scaffold.config.label : '';
      },
      // every nested panel and list: the rows' (one each, docked) and the windows'
      nests: function() {
        // context, for window titles: the record it belongs to. A row's form:
        // the row's label (the form's title has the type). A row's nested
        // list: the row's label and list, "Administrators (Groups)". A new
        // record: the record this list is nested in.
        const list = [];
        if (this.panel) list.push({ key: nest_key(this.panel), kind: 'panel', data: this.panel, item_id: null, popped: false, context: this.parent_label });
        if (this.recyclebin.visible && this.recyclebin.scaffold) list.push({ key: nest_key(this.recyclebin.scaffold), kind: 'scaffold', data: this.recyclebin.scaffold, item_id: RECYCLEBIN, popped: false, hidden: this.recyclebin.hidden, context: this.parent_label });
        for (const item of (this.scaffold && this.scaffold.items) || []) {
          if (item._panel_) list.push({ key: nest_key(item._panel_), kind: 'panel', data: item._panel_, item_id: item.id, popped: false, context: item._label_ });
          else if (item._scaffold_) list.push({ key: nest_key(item._scaffold_), kind: 'scaffold', data: item._scaffold_, item_id: item.id, popped: false, hidden: !!item._hidden_, context: this.nest_context(item, 'scaffold') });
        }
        for (const w of this.windows) {
          const item = w.item_id == null ? null : this.nest_item(w.item_id);
          list.push({ key: nest_key(w.data), kind: w.kind, data: w.data, item_id: w.item_id, popped: true, focus: w.focus, hidden: w.hidden, context: item ? this.nest_context(item, w.kind) : w.context });
        }
        return list;
      },
      items: function() {
        if (!('_order_' in this.scaffold.sorting) || this.scaffold.sorting['_order_'].length == 0 || this.scaffold.sorting['_default_']) return this.scaffold.items;
        let sorted_items = this.scaffold.items.slice().sort((a, b) => {
          for (let col of this.scaffold.sorting['_order_']) {
            if (!(col in a) || !(col in b)) continue;
            let asc = (this.scaffold.sorting[col].indexOf('down') >= 0);
            let a_sort_value = a[col].sort_value === undefined ? a[col].value : a[col].sort_value;
            let b_sort_value = b[col].sort_value == undefined ? b[col].value : b[col].sort_value;
            if (a_sort_value > b_sort_value || a_sort_value == null) return (asc ? 1 : -1);
            else if (a_sort_value < b_sort_value || b_sort_value == null) return (asc ? -1 : 1);
          }
          return 0;
        });
        return sorted_items;
      },
      markall_checked_state: function() {
        var checked_once = false, checked_all = true;
        for (let item of this.scaffold.items) {
          if (item._mark_) checked_once = true;
          else if (item._mark_ == false) checked_all = false;
        }
        return checked_once && checked_all;
      },
      markall_indeterminate_state: function() {
        var unchecked = 0;
        var checked = 0;
        for (let item of this.scaffold.items) {
          if (item._mark_ == undefined) continue;
          else if (item._mark_) checked++;
          else unchecked++;
        }
        return !(unchecked == 0 || checked == 0);
      },
      pagination_page_options: function() {
        var options = [];
        for (var i = 0; i <= Math.ceil(this.scaffold.pagination.total / this.scaffold.pagination.size); i++) {
          if (i > 0 && i == Math.ceil(this.scaffold.pagination.total / this.scaffold.pagination.size)) break;
          var start = (i * this.scaffold.pagination.size) + 1;
          var stop = (i + 1) * this.scaffold.pagination.size;
          if (start > this.scaffold.pagination.total) start = this.scaffold.pagination.total;
          if (stop > this.scaffold.pagination.total) stop = this.scaffold.pagination.total;
          options.push({ text: this.scaffold.pagination.text.replace('%{page}', i + 1).replace('%{start}', start).replace('%{stop}', stop).replace('%{total}', this.scaffold.pagination.total + (this.scaffold.pagination.estimated ? '+' : '')), value: i + 1 }); // (estimated: at least that many)
        }
        return options;
      },
      pagination_size_options: function() {
        var options = [ 15, 20, 25, 30, 50, 75, 100 ];
        if (options.indexOf(this.scaffold.pagination.size) < 0) options.push(this.scaffold.pagination.size);
        return options.sort((a, b) => { return a - b });
      },
      search_columns: function() {
        var checkboxes = [], numbers = [], strings = [], dates = [];
        for (let col of this.scaffold.config.search.columns) {
          if (this.scaffold.config.search.optional_columns.indexOf(col) >= 0) continue;
          if (!!!this.scaffold.config.columns[col].show_nested_column && this.scaffold.nesting && this.scaffold.config.columns[col].association && this.scaffold.nesting.parent == this.scaffold.config.columns[col].association.model) continue;
          if (this.scaffold.config.columns[col].search_ui == 'checkbox' || this.scaffold.config.columns[col].search_ui == 'select') checkboxes.push(col);
          else if (this.scaffold.config.columns[col].search_ui == 'number') numbers.push(col);
          else if (['date', 'datetime', 'duration', 'time'].indexOf(this.scaffold.config.columns[col].search_ui) >= 0) dates.push(col);
          else strings.push(col);
        }
        return checkboxes.sort().concat(strings.sort()).concat(numbers.sort()).concat(dates.sort());
      },
      search_optional_columns: function() {
        var checkboxes = [], numbers = [], strings = [], dates = [];
        for (let col of this.scaffold.config.search.optional_columns) {
          if (this.scaffold.nesting && this.scaffold.config.columns[col].association && this.scaffold.nesting.parent == this.scaffold.config.columns[col].association.model) continue;
          if (this.scaffold.config.columns[col].search_ui == 'checkbox' || this.scaffold.config.columns[col].search_ui == 'select') checkboxes.push(col);
          else if (this.scaffold.config.columns[col].search_ui == 'number') numbers.push(col);
          else if (['date', 'datetime', 'duration', 'time'].indexOf(this.scaffold.config.columns[col].search_ui) >= 0) dates.push(col);
          else strings.push(col);
        }
        return checkboxes.sort().concat(strings.sort()).concat(numbers.sort()).concat(dates.sort());
      },
      search_params: function() {
        var params = [];
        for (var col in this.scaffold.searching.columns) {
          var search_col = this.scaffold.searching.columns[col];
          let value1 = search_col['value1'];
          let value2 = search_col['value2'];
          if (['is_null', 'is_not_null'].indexOf(search_col['operator']) >= 0) {
            value1 = null;
            value2 = null;
          }
          else if (search_col['value1'] == '') continue;
          else if (this.search_kind(col, search_col['operator']) == 'datetime') {
            if (value1 && value1.length > 0) value1 = new Date(value1);
            if (value2 && value2.length > 0) value2 = new Date(value2);
          }
          else if (this.search_kind(col, search_col['operator']) == 'select') {
            const choice = this.search_choices(col).find((c) => String(c[0]) == String(value1));
            value1 = choice ? choice[1] : value1;
            if (search_col['operator'] != 'range_overlaps') value2 = null;
          }
          else if (this.scaffold.config.columns[col].search_ui == 'file' && this.search_kind(col, search_col['operator']) == 'number') {
            const unit = search_col['unit'] || 'MB';
            if (value1 !== '' && value1 != null) value1 = value1 + ' ' + unit;
            if (value2 !== '' && value2 != null) value2 = value2 + ' ' + unit;
          }
          const op = this.search_operators(col).find((o) => o.value == search_col['operator']); // (its label as the column offers it: "has a file")
          params.push({ label: this.scaffold.config.columns[col].label, operator: (op ? op.label : this.$i18n.translate('scaffold', 'search.' + search_col['operator'], search_col['operator'])).toLowerCase(), value1: value1, value2: value2 });
        }
        return params;
      },
      // the list's columns in the person's order (the Columns menu), the
      // nesting parent's column left out
      ordered_columns: function() {
        const list_columns = this.scaffold.config.list.columns.filter((col) =>
          !(this.scaffold.nesting && this.scaffold.config.columns[col].association && this.scaffold.nesting.parent == this.scaffold.config.columns[col].association.model && !this.scaffold.config.columns[col].show_nested_column));
        const order = (this.scaffold.preferences && this.scaffold.preferences.column_order) || [];
        if (order.length == 0) return list_columns;
        return order.filter((col) => list_columns.includes(col)).concat(list_columns.filter((col) => !order.includes(col))); // columns added since: after them
      },
      visible_columns: function() {
        // less the columns the person hid (one always stays)
        const shown = this.ordered_columns.filter((col) => !this.hidden_columns.includes(col));
        return shown.length > 0 ? shown : this.ordered_columns;
      },
      hidden_columns: function() {
        return (this.scaffold.preferences && this.scaffold.preferences.hidden_columns) || [];
      },
      // phones: columns whose values are long in any row take the card's full
      // width on every card, so the cards stay uniform
      wide_columns: function() {
        return this.visible_columns.filter((col) => this.items.some((item) => this.text_length(item[col]) > 18));
      },
      sortable_columns: function() {
        return this.visible_columns.filter((col) => this.scaffold.config.columns[col].sortable);
      },
      // every sort key in order: [ [ col, 'sort-down' (A-Z) | 'sort-up' (Z-A) ], ... ]
      sort_keys: function() {
        const sorting = this.scaffold.sorting || {};
        const order = sorting['_order_'] || Object.keys(sorting).filter((k) => k[0] != '_');
        return order.filter((col) => [ 'sort-down', 'sort-up' ].includes(sorting[col]) && this.scaffold.config.columns[col])
                    .map((col) => [ col, sorting[col] ]);
      },
      // the first sort key and its direction ('sort-down' ascending, 'sort-up' descending)
      current_sort: function() {
        const sorting = this.scaffold.sorting || {};
        const col = (sorting['_order_'] || [])[0] || Object.keys(sorting).find((k) => k[0] != '_');
        return { col: col || '', dir: col ? sorting[col] : null };
      },
      vs_class: function() {
        var css_class = this.scaffold.config.route_key + '-view';
        if (this.level == 0) return css_class;
        css_class = css_class + ' ' + (this.level % 2 == 0 ? 'vs-even' : 'vs-odd');
        return css_class;
      },
    },
    methods: {
      safe_html: sanitizeHtml, // what v-html renders (sanitize.js)
      association: function(item, col, e) {
        if (!this.scaffold.config.columns[col].association) return;
        let url = this.scaffold.config.columns[col].association.route_path || item['_routes_'][col];
        let params = {};
        this.$http.indicator = e;
        if  (this.scaffold.config.columns[col].association.multiple) {
          params['_nesting_'] = { parent: this.scaffold.config.model, parent_id: item.id, association: col };
          params['_pagination_'] = { page: 1 };
          if (this.nest_window_focus('scaffold', item.id, { url: url, params: params })) return; // already in a window
          if (item._scaffold_ && item._hidden_ && this.nest_identity('scaffold', item._scaffold_) == this.nest_identity('scaffold', { url: url, params: params })) {
            item._hidden_ = false; // docked and hidden: shown as it was
            return;
          }
          if (item._scaffold_ && !this.popout_default()) item._scaffold_ = { url: url, params: params };
          else {
            this.$http({ url: url, params: params }).then((result) => {
              if (result.data._scaffold_) this.nest_open('scaffold', item, { url: url, params: params, prefetch: { scaffold: result.data._scaffold_, execjs: result.data._execjs_} });
            }).catch((error) => {});
          }
        } else {
          url = url + '/' + item[col].id;
          params['_id_'] = item.id;
          this.$http({
            url: url,
            headers: { 'vs-id': this.vsid },
            params: params
          }).catch((error) => {});
        }
      },
      // the cell a row's nested panel or list docks in (null: the new-record form)
      nest_cell: function(item_id) {
        return this.vsid + '-' + (item_id == null ? 'new' : item_id);
      },
      nest_context: function(item, kind) {
        const type = kind == 'scaffold' && this.scaffold.config.label; // the parent list's label, e.g. "Groups"
        return type ? item._label_ + ' (' + type + ')' : item._label_;
      },
      // what a nested panel or list shows, to tell the same one opened again:
      // a list by its address and association, a form by its title
      // ("Edit (Group)") and record
      nest_identity: function(kind, data) {
        if (kind == 'scaffold') return 'scaffold ' + data.url + ' ' + JSON.stringify((data.params && data.params._nesting_) || null);
        return 'panel ' + data.label;
      },
      // the window already showing this, brought to the front (true), if any
      nest_window_focus: function(kind, item_id, data) {
        const identity = this.nest_identity(kind, data);
        const w = this.windows.find((w) => w.kind == kind && w.item_id == item_id && this.nest_identity(w.kind, w.data) == identity);
        if (w) { w.hidden = false; w.focus = (w.focus || 0) + 1; } // (a hidden one: shown again, as it was)
        return !!w;
      },
      // config panel_popout (Configuration): nested lists and forms open in
      // windows (on phones and tablets, filling the screen) or in their row
      popout_default: function() {
        return this.$util.shared.settings.panel_popout !== false;
      },
      // a nested list or form, opened in a window
      nest_open: function(kind, item, data) {
        const item_id = item ? item.id : null;
        if (this.nest_window_focus(kind, item_id, data)) return;
        if (!this.popout_default()) {
          if (!item) this.panel = data;
          else if (kind == 'panel') item._panel_ = data;
          else item._scaffold_ = data;
          return;
        }
        this.windows.push({ kind: kind, data: data, item_id: item_id, context: item ? this.nest_context(item, kind) : this.parent_label });
      },
      nest_item: function(item_id) {
        return ((this.scaffold && this.scaffold.items) || []).find((i) => i.id == item_id);
      },
      // how many windows a nested list has open (it tells as they change); a
      // hidden one goes once the last of them closes
      nest_windows: function(nest, count) {
        this.child_counts[nest.key] = count;
        if (nest.popped) {
          const w = this.windows.find((w) => nest_key(w.data) == nest.key);
          if (!w) return;
          w.children = count;
          if (w.hidden && count == 0) this.windows = this.windows.filter((x) => x !== w);
        } else if (count == 0 && nest.kind == 'scaffold') { // docked and hidden, nothing below it open now: closed
          if (nest.item_id == RECYCLEBIN) { if (this.recyclebin.hidden) this.recyclebin_close(); }
          else { const item = this.nest_item(nest.item_id); if (item && item._hidden_) { item._hidden_ = false; this.nesting_close(item.id); } }
        }
      },
      // A record deleted elsewhere: everything open for it (its docked form
      // or list, its windows, hidden ones too, and the windows below them)
      // closes, and a dialog says so
      nest_remove_deleted: function(id, item) {
        const windows = this.windows.filter((w) => w.item_id == id);
        const docked = item && (item._panel_ || item._scaffold_);
        if (!windows.length && !docked) return;
        const label = (item && item._label_) || (windows[0] && windows[0].context) || '';
        this.windows = this.windows.filter((w) => w.item_id != id);
        if (item) { item._panel_ = null; item._scaffold_ = null; item._hidden_ = false; }
        const t = (key, fallback) => this.$i18n.translate('scaffold', key, fallback);
        const escaped = String(label).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
        this.$dialog.alert(t('texts.record_deleted_title', 'Record deleted'), t('texts.record_deleted', "'%{label}' was deleted: what was open for it has been closed.").replace('%{label}', escaped), 'is-warning');
      },
      // a window below docked back into a nested list that is hidden: shown,
      // and so are the hidden ones above it
      nest_reveal: function(nest) {
        if (nest.popped) {
          const w = this.windows.find((w) => nest_key(w.data) == nest.key);
          if (w && w.hidden) { w.hidden = false; w.focus = (w.focus || 0) + 1; }
        } else if (nest.item_id == RECYCLEBIN) this.recyclebin.hidden = false;
        else { const item = this.nest_item(nest.item_id); if (item) item._hidden_ = false; }
        if (this.vs_window && this.vs_window.hidden) this.$emit('reveal');
      },
      nest_restorable: function(nest) {
        return nest.item_id == null || nest.item_id == RECYCLEBIN || !!this.nest_item(nest.item_id);
      },
      // into a window: the row can open another nested panel or list
      nest_popout: function(nest) {
        const item = this.nest_item(nest.item_id);
        if (nest.item_id == RECYCLEBIN) this.recyclebin.visible = false;
        else if (nest.item_id == null) this.panel = null;
        else if (nest.kind == 'panel') item._panel_ = null;
        else item._scaffold_ = null;
        if (this.nest_window_focus(nest.kind, nest.item_id, nest.data)) return; // the same is in a window already: that one
        this.windows.push({ kind: nest.kind, data: nest.data, item_id: nest.item_id, context: nest.context }); // context: for when the row has gone
      },
      // back into its row, in place of what the row shows there now
      nest_restore: function(nest) {
        if (this.vs_window && this.vs_window.hidden) this.$emit('reveal'); // docking into this list while it is hidden: shown
        const item = this.nest_item(nest.item_id);
        if (nest.item_id != null && nest.item_id != RECYCLEBIN && !item) return;
        this.windows = this.windows.filter((w) => nest_key(w.data) != nest.key);
        if (nest.item_id == RECYCLEBIN) { this.recyclebin.scaffold = nest.data; this.recyclebin.visible = true; }
        else if (nest.item_id == null) this.panel = nest.data;
        else if (nest.kind == 'panel') { item._scaffold_ = null; item._panel_ = nest.data; }
        else { item._panel_ = null; item._scaffold_ = nest.data; }
      },
      nest_close: function(nest, e) {
        // a list whose own windows are still open (its recycle bin, a nested
        // list): hidden, not closed, so they keep their parent (to dock back
        // into); opened again, it shows as it was
        const w = nest.popped && nest.kind == 'scaffold' && this.windows.find((w) => nest_key(w.data) == nest.key);
        if (w && w.children > 0) { w.hidden = true; return; }
        if (!nest.popped && nest.kind == 'scaffold' && (this.child_counts[nest.key] || 0) > 0) { // docked: the same, in its place
          if (nest.item_id == RECYCLEBIN) this.recyclebin.hidden = true;
          else { const item = this.nest_item(nest.item_id); if (item) item._hidden_ = true; }
          return;
        }
        if (nest.item_id == RECYCLEBIN) return this.recyclebin_close(); // (no row to recount)
        if (nest.popped) {
          this.windows = this.windows.filter((w) => nest_key(w.data) != nest.key);
          if (nest.kind == 'scaffold' && nest.item_id != null) this.nesting_close(nest.item_id, e, true); // the row's counts; what the row shows stays
        } else if (nest.kind == 'panel') this.panel_close(nest.item_id == null ? null : this.nest_item(nest.item_id));
        else this.nesting_close(nest.item_id, e);
      },
      panel_close: function(item) {
        if (item == null) this.panel = null;
        else item._panel_ = null;
        this.$nextTick(() => {
          if (item) this.$refs['tr_item_' + item.id][0].scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'start' });
        });
      },
      // keep: the row's nested panel or list stays open (a window closed)
      nesting_close: function(id, e, keep) {
        if (keep) (this.keep_nesting = this.keep_nesting || {})[id] = true;
        this.$http.indicator = e;
        this.$http({
          url: this.scaffold.config.route_path,
          headers: { 'vs-id': this.vsid },
          params: { 'id': id }
        }).catch((error) => {});
      },
      // Live update signal from the server (another user or tab changed data).
      live_signal: function(signal) {
        if (signal.type !== 'change' || !this.scaffold || !this.scaffold.config || signal.model !== this.scaffold.config.model) return;
        // this list's own change: it updated itself from the response, except
        // counts in parent rows ('related'), which only the server recounts
        if (signal.own && signal.view && signal.view === this.vsid && signal.action !== 'related') return;
        if (signal.action === 'updated') { // the same warning in edit forms popped out
          for (const w of this.windows) if (w.kind == 'panel' && w.item_id == signal.id && w.data.lock_version !== undefined) w.data.conflict = true;
        }
        const item = (this.scaffold.items || []).find((i) => i.id == signal.id);
        if (signal.action === 'deleted') this.nest_remove_deleted(signal.id, item); // what was open for it closes
        if (item) {
          if (signal.action === 'deleted') { item._deleted_ = true; return; }
          // someone changed the record open in an edit form here: warn, keep the form
          if (signal.action === 'updated' && item._panel_ && item._panel_.lock_version !== undefined) { item._panel_.conflict = true; return; }
          this.live_refresh_row_soon(item); // a child added or removed: its counts, re-read once for a burst of signals
          return;
        }
        if (signal.action === 'related') return; // parent row not on this page
        clearTimeout(this.live_timer);
        this.live_timer = setTimeout(() => this.live_list_changed(), 800);
      },
      // several signals for one row in a moment (a batch of children): one re-read
      live_refresh_row_soon: function(item) {
        this.row_timers = this.row_timers || {};
        clearTimeout(this.row_timers[item.id]);
        this.row_timers[item.id] = setTimeout(() => { delete this.row_timers[item.id]; this.live_refresh_row(item); }, 150);
      },
      // Re-read one row's values; open panels and marks stay as they are.
      live_refresh_row: function(item) {
        this.$axios({ url: this.scaffold.config.route_path, params: { id: item.id, '_nesting_': this.scaffold.nesting } }).then((response) => {
          const fresh = response.data && response.data.item;
          if (!fresh) return;
          for (const [key, value] of Object.entries(fresh)) {
            if (!['_panel_', '_scaffold_', '_mark_', '_highlight_'].includes(key)) item[key] = value;
          }
        }).catch((error) => {
          if (error.response && [401, 403, 404].includes(error.response.status)) item._deleted_ = true;
        });
      },
      // Rows were added or removed: refresh if nothing is open, else offer it.
      live_list_changed: function() {
        const busy = this.panel || Object.keys(this.marks).length > 0 || (this.scaffold.items || []).some((i) => i._panel_ || i._scaffold_);
        if (busy) this.changes_pending = true;
        else this.live_reload();
      },
      live_reload: function() {
        this.changes_pending = false;
        this.$http({
          url: this.scaffold.config.route_path,
          headers: { 'vs-id': this.vsid },
          params: {
            '_nesting_': this.scaffold.nesting,
            '_pagination_': { page: this.scaffold.pagination.page, size: this.scaffold.pagination.size },
            '_searching_': this.scaffold.searching,
            '_sorting_': this.scaffold.sorting
          }
        }).catch((error) => {});
      },
      refresh: function(reset = true) {
        if (!this.data || !this.data.url || this.data.url == '') return;
        if (this.data.prefetch) {
          this.scaffold = this.data.prefetch.scaffold;
          if (reset) this.reset();
          this.$nextTick(() => {
            if (this.data.prefetch.execjs) this.run_execjs(this.data.prefetch.execjs);
            delete this.data.prefetch;
            this.$refs.scaffold.scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'start' });
          });
        } else {
          this.resetting = reset;
          console.log('refreshing: ', reset);
          this.$http({
            url: this.data.url,
            headers: { 'vs-id': this.vsid },
            params: this.data.params
          }).catch((error) => {});
        }
      },
      // the recycle bin, like a nested list: in a window (config panel_popout)
      // or docked above the list; again: closed (a window: brought to the front)
      toggle_recyclebin: function(e) {
        e.target.blur();
        if (this.recyclebin.visible && this.recyclebin.hidden) { this.recyclebin.hidden = false; return; } // shown as it was
        if (this.recyclebin.visible) return this.nest_close(this.nests.find((n) => n.item_id == RECYCLEBIN && !n.popped));
        const open = this.windows.find((w) => w.item_id == RECYCLEBIN);
        if (open) { open.hidden = false; open.focus = (open.focus || 0) + 1; return; }
        this.$http.indicator = e;
        this.$http({ url: this.scaffold.config.route_path + '/recycle_list', params: { '_nesting_': this.scaffold.nesting }}).then((response) => {
          if (!response.data._scaffold_) return;
          const data = { url: this.scaffold.config.route_path + '/recycle_list', prefetch: { scaffold: response.data._scaffold_, execjs: response.data._execjs_ } };
          // its title says which bin; the context, the record this list is nested in (as for the list's own windows)
          if (this.popout_default()) this.windows.push({ kind: 'scaffold', data: data, item_id: RECYCLEBIN, context: this.parent_label });
          else { this.recyclebin.scaffold = data; this.recyclebin.visible = true; }
        }).catch((error) => {});
      },
      recyclebin_close: function() {
        this.recyclebin.visible = false;
        this.recyclebin.hidden = false;
        this.windows = this.windows.filter((w) => w.item_id != RECYCLEBIN);
      },
      toggle_search: function(e) {
        e.target.blur();
        this.searching.visible = !this.searching.visible
      },
      reset: function() {
        this.resetting = false;
        this.panel = null;
        this.recyclebin_close();
        this.marks = {};
        this.search_reset();
        this.search_text_reset();
        this.search_show_current();
      },
      // the search the list has (its default, config search defaults, when
      // it opened) shown in the search form: changed or cleared there
      search_show_current: function() {
        const current = (this.scaffold.searching || {}).columns || {};
        for (const col in current) {
          if (!(col in this.searching.columns) || !current[col] || typeof current[col] != 'object') continue;
          Object.assign(this.searching.columns[col], current[col]);
          if (this.scaffold.config.search.optional_columns.indexOf(col) >= 0) this.searching.optional = true;
        }
      },
      mark: function(item) {
        if (item._mark_) {
          delete this.marks[item.id];
          item._mark_ = false;
        } else {
          item._mark_ = true;
          this.marks[item.id] = { id: item.id, label: item._label_, lock_version: item._lock_version_ };
        }
      },
      contextmenu_close: function() {
        if (this.contextmenu.on_close) this.contextmenu.on_close();
        this.contextmenu.visible = false;
      },
      disable_double_click: function(e) {
        // this is to prevent 'select all' with Chrome on double clicks
        if (e.detail > 1) e.preventDefault();
      },
      goto: function(page, e) {
        if (!e) document.activeElement.blur();
        this.$http.indicator = e;
        this.$http({
          url: this.scaffold.config.route_path,
          headers: { 'vs-id': this.vsid },
          params: {
            '_nesting_': this.scaffold.nesting,
            '_pagination_': { page: page, size: this.scaffold.pagination.size },
            '_searching_': this.scaffold.searching,
            '_sorting_': this.scaffold.sorting
          }
        }).catch((error) => {});
      },
      mark_all: function(e) {
        for (let item of this.scaffold.items) {
          if (item._mark_ == undefined) continue;
          item._mark_ = e.target.checked;
          if (item._mark_) this.marks[item.id] = { id: item.id, label: item._label_, lock_version: item._lock_version_ };
          else delete this.marks[item.id];
        }
      },
      mark_clear: function() {
        for (let item of this.scaffold.items) {
          if (item._mark_ == undefined) continue;
          item._mark_ = false;
        }
        this.marks = {};
      },
      mark_contextmenu: function(e) {
        let items = [];
        items.push({ header: 'Selections', background: '#666' });
        let select_all = () => {
          for (let item of this.scaffold.items) {
            if (item._mark_ == undefined) continue;
            item._mark_ = true;
            this.marks[item.id] = { id: item.id, label: item._label_, lock_version: item._lock_version_ };
          }
        }
        items.push({ label: 'Select all', icon: 'fa-check-square', perform: select_all });
        let deselect_all = () => {
          for (let item of this.scaffold.items) {
            if (item._mark_ == undefined) continue;
            item._mark_ = false;
            delete this.marks[item.id]
          }
        }
        items.push({ label: 'Deselect all', icon: 'fa-square', perform: deselect_all });
        let invert_selections = () => {
          for (let item of this.scaffold.items) {
            if (item._mark_ == undefined) continue;
            if (item._mark_) {
              item._mark_ = false;
              delete this.marks[item.id];
            } else {
              item._mark_ = true;
              this.marks[item.id] = { id: item.id, label: item._label_, lock_version: item._lock_version_ };
            }
          }
        }
        items.push({ label: 'Invert selections', icon: 'fa-retweet', perform: invert_selections });
        this.contextmenu.show(e.clientX, e.clientY, items);
      },
      mark_toggle: function(e) {
        if (e.target.tagName != 'TH') return;
        for (let item of this.scaffold.items) {
          if (item._mark_ == undefined) continue;
          if (item._mark_) {
            item._mark_ = false;
            delete this.marks[item.id];
          } else {
            item._mark_ = true;
            this.marks[item.id] = { id: item.id, label: item._label_, lock_version: item._lock_version_ };
          }
        }
      },
      // Downloads an action's file (the built-in Export): one row, the marked
      // rows, or the list (under its parent row when nested); the list as it
      // stands (list_state: the CSV export), searched and sorted as shown.
      download_action: function(action, type, row, marks) {
        const params = { '_nesting_': this.scaffold.nesting };
        if (type == 'batch') params['_batch_'] = marks;
        if (action.list_state) {
          params['_searching_'] = this.scaffold.searching;
          params['_sorting_'] = this.scaffold.sorting;
        }
        const url = action.url.replace(':id', (type != 'batch' && row) ? row.id : 0);
        if (action.background) {
          // made in the background (an export): its progress at the bottom of
          // the page, the file downloaded when it's ready (App.vue, export_signal)
          params['_background_'] = 1;
          this.$http.get(url, { params: params }).then((response) => {
            if (response.data && response.data['_message_']) this.$dialog.alert(response.data['_message_'].label, response.data['_message_'].text, response.data['_message_'].css_class);
          }).catch((error) => {
            const message = error && error.response && error.response.data && error.response.data['_message_'];
            if (message) this.$dialog.alert(message.label, message.text, message.css_class);
          });
          return;
        }
        const query = legacyParamsSerializer(params);
        window.location.assign(url + (query ? '?' + query : ''));
      },
      // Runs a client action: { client: 'name' } in the model's actions, the
      // function registered as mountVueScaffold({ actions: { name(context) } }).
      perform_client_action: function(action, type, row, marks) {
        const handler = (this.$actions || {})[action.client];
        if (typeof handler != 'function') {
          this.$dialog.alert(this.$i18n.translate('scaffold', 'texts.error', 'Error'), `Action ${action.client} is not registered`, 'is-danger');
          return;
        }
        // url: the list's path (a searched menu entry's URL carries its search)
        const context = {
          action: action.name, type: type, row: (type == 'batch' ? null : row), records: (type == 'batch' ? marks : (row ? [ row ] : [])),
          model: this.scaffold.config.model, url: this.data.url.split('?')[0], scaffold: this, http: this.$http,
          refresh: () => this.refresh()
        };
        const run = () => Promise.resolve().then(() => handler(context)).catch((error) => {
          if (error) this.$dialog.alert(this.$i18n.translate('scaffold', 'texts.error', 'Error'), String(error.message || error), 'is-danger');
        });
        if (!action.confirm) return run();
        let content = action.confirm_text || (row && row['_label_']) || '';
        if (type == 'batch') content = '<ol><li>' + marks.map((m) => m.label).join('</li><li>') + '</li></ol>';
        this.$dialog.confirm(this.$i18n.translate('scaffold', 'texts.confirmation', 'Confirmation') + ': ' + action.label, content, action.label,
          this.$i18n.translate('scaffold', 'buttons.cancel', 'Cancel'), 'is-danger').then(([ee, f]) => { run().finally(() => f()) }).catch((reason) => { if (Array.isArray(reason) && reason[1]) reason[1]() });
      },
      row_contextmenu: function(row, e) {
        if (this.contextmenu.on_close) this.contextmenu.on_close();
        var marks = Object.values(this.marks);
        if (row) row._highlight_ = true;
        var types = { batch: [], collection: [], member: [], security: [] };
        for (let action_name in this.scaffold.config.actions) {
          let action = Object.assign({}, this.scaffold.config.actions[action_name]);
          action['name'] = action_name;
          if (marks.length > 0 && action.type == 'member' && action.batch) types.batch.push(action);
          if (!action.type || (!row && action.type == 'member')) continue;
          let tmp = Object.assign({}, action);
          tmp.batch = false;
          if (row && action.type == 'member' && !row['_actions_'][action_name]) tmp.enabled = false;
          if (row || action.type == 'collection') types[action.type].push(tmp);
        }
        var menus = [];
        for (let type in types) {
          if (types[type].length == 0) continue;
          if (type == 'batch') menus.push({ header: this.$i18n.translate('scaffold', 'batch.label', 'Batch') });
          else if (type == 'collection') menus.push({ header: this.scaffold.config.contextmenu_label || this.scaffold.config.label });
          else if (type == 'member') menus.push({ header: this.$i18n.translate('scaffold', 'texts.selection', 'Selection') });
          else if (type == 'security') menus.push({ header: this.$i18n.translate('scaffold', 'texts.security', 'Security') });
          let actions = types[type].sort((a,b) => { return a.order - b.order });
          for (let action of actions) {
            let disabled = (row && (type == 'member' || action.member) ? !row['_actions_'][action.name] : !action.enabled);
            if (action.name == 'create' && this.panel) disabled = true;
            if (disabled && action.hidden) continue;
            let menu_item = { name: action.name, label: action.label, disabled: disabled, icon: action.icon };
            if (action.download) {
              // a file (export): the browser downloads it over HTTP
              menu_item.perform = () => this.download_action(action, type, row, marks);
              menus.push(menu_item);
              continue;
            }
            if (action.client) {
              // the app's own action (mountVueScaffold({ actions })), run in the browser
              menu_item.perform = () => this.perform_client_action(action, type, row, marks);
              menus.push(menu_item);
              continue;
            }
            // custom actions need no method (the socket ignores it); uploads go over HTTP as POST
            menu_item.action = { type: type, confirm: action.confirm, confirm_text: action.confirm_text, preview: action.preview, method: action.method || (action.upload || action.upload_multiple ? 'POST' : 'GET'), url: action.url, headers: { 'vs-id': this.vsid }, params: { '_nesting_': this.scaffold.nesting } };
            if (action.upload) menu_item.upload = true;
            else if (action.upload_multiple) menu_item.upload_multiple = true;
            if (type == 'batch') menu_item.action.params['_batch_'] = (action.batch_form ? true : marks);
            else if ((action.member || type == 'member') && row) {
              menu_item.action.id = row.id
              menu_item.action.params['lock_version'] = row['_lock_version_']
              menu_item.action.label = row['_label_'];
            }
            else if (action.name == 'list') {
              menu_item.action.params = { '_nesting_': this.scaffold.nesting, '_pagination_': this.scaffold.pagination, '_searching_': this.scaffold.searching, '_sorting_': this.scaffold.sorting };
            }
            menus.push(menu_item);
          }
        }
        if (!row && this.scaffold.config.list.columns.length > 1) {
          // the Columns and Sort menus, also where there are no headers to
          // right-click (phones) or no long-press menu (iOS) or Shift key;
          // opened once this one closes
          const at = { clientX: e.clientX, clientY: e.clientY };
          menus.push({ divider: true });
          menus.push({ label: this.$i18n.translate('scaffold', 'columns.menu', 'Columns...'), icon: 'fa-columns', perform: () => this.$nextTick(() => this.column_contextmenu(null, at)) });
          // several sort keys without Shift+click (touch screens)
          if (this.sortable_columns.length > 0) menus.push({ label: this.$i18n.translate('scaffold', 'sorting.menu', 'Sort...'), icon: 'fa-sort-amount-down-alt', perform: () => this.$nextTick(() => this.sort_contextmenu(at)) });
        }
        this.contextmenu.show(e.clientX, e.clientY, menus, row, () => { if (row) row._highlight_ = false });
        this.$util.clear_selection();
      },
      search: function(e) {
        // date-time inputs hold local time: send it as UTC
        const columns = {};
        for (const col in this.searching.columns) {
          const condition = Object.assign({}, this.searching.columns[col]);
          if (this.search_kind(col) == 'datetime') {
            for (const key of [ 'value1', 'value2' ]) {
              const date = condition[key] ? new Date(condition[key]) : null;
              if (date && !isNaN(date)) condition[key] = date.toISOString();
            }
          }
          columns[col] = condition;
        }
        this.$http.indicator = e;
        this.$http({
          url: this.scaffold.config.route_path,
          headers: { 'vs-id': this.vsid },
          params: {
            '_nesting_': this.scaffold.nesting,
            '_pagination_': { page: 1, size: this.scaffold.pagination.size },
            '_searching_': { columns: columns, text: this.searching.text },
            '_sorting_': this.scaffold.sorting
          }
        }).catch((error) => {});
      },
      // The column header's context menu (also "Columns..." in the list's
      // menu, col null): hide this column, show or hide any list column (the
      // menu stays open for more), show them all again, drag a column to
      // another place, or go back to the default order. Kept in the person's preferences for this model
      // (Handler::Preferences).
      column_contextmenu: function(col, e) {
        this.$util.clear_selection();
        const column = col && this.scaffold.config.columns[col]; // none: opened from the list's menu
        if (column) column._highlight_ = true;
        this.contextmenu.show(e.clientX, e.clientY, this.column_menu_items(col), col, () => { if (column) column._highlight_ = false });
      },
      column_menu_items: function(col) {
        const t = (key, fallback) => this.$i18n.translate('scaffold', key, fallback);
        const columns = this.scaffold.config.columns;
        const shown = this.visible_columns;
        const hidden = this.hidden_columns;
        // a toggle saves, then shows the menu again with the new checkmarks
        const toggle = (list) => () => { this.save_hidden_columns(list); this.contextmenu.items = this.column_menu_items(col); };
        const items = [ { header: t('columns.label', 'Columns'), background: '#666' } ];
        if (col) items.push({ label: t('columns.hide', 'Hide this column'), icon: 'fa-eye-slash', disabled: !shown.includes(col) || shown.length <= 1, perform: () => this.save_hidden_columns(hidden.concat([ col ])) });
        if (hidden.length > 0) items.push({ label: t('columns.show_all', 'Show all columns'), icon: 'fa-undo', perform: () => this.save_hidden_columns([]) });
        const ordered = !!(this.scaffold.preferences && (this.scaffold.preferences.column_order || []).length);
        if (ordered) items.push({ label: t('columns.default_order', 'Default order'), icon: 'fa-sort-amount-down-alt', keep_open: true, perform: () => { this.save_column_order([]); this.contextmenu.items = this.column_menu_items(col); } });
        items.push({ divider: true });
        // each column: ticked when shown; dragged by its grip to another place
        const reorder = (keys) => { this.save_column_order(keys); this.contextmenu.items = this.column_menu_items(col); };
        for (const c of this.ordered_columns) {
          if (!columns[c]) continue;
          const visible = shown.includes(c);
          const list = visible ? hidden.concat([ c ]) : hidden.filter((h) => h != c);
          items.push({ label: columns[c].label, icon: visible ? 'fa-check-square' : 'fa-square', icon_style: visible ? 'fas' : 'far', disabled: visible && shown.length <= 1, keep_open: true, perform: toggle(list), drag: 'columns', key: c, reorder: reorder });
        }
        return items;
      },
      save_column_order: function(order) {
        this.save_preferences({ column_order: order });
      },
      save_hidden_columns: function(hidden) {
        this.save_preferences({ hidden_columns: hidden });
      },
      // the person's list preferences for this model (Handler::Preferences):
      // shown at once, kept by the server, taken back if it refuses
      save_preferences: function(changes) {
        const before = this.scaffold.preferences;
        this.scaffold.preferences = Object.assign({}, before, changes);
        this.$http({
          method: 'PUT',
          url: this.scaffold.config.route_path.replace(/\/recycle_list$/, '') + '/preferences',
          headers: { 'vs-id': this.vsid },
          data: changes
        }).then((response) => {
          if (response.data && response.data._preferences_) this.scaffold.preferences = response.data._preferences_;
        }).catch((error) => { this.scaffold.preferences = before; });
      },
      // the input a search value gets: a column's own (checkbox, select,
      // number, date, ...), a range's bounds, an array's items (for Has item;
      // text for Contains), none for a file
      search_kind: function(col, operator) {
        const column = this.scaffold.config.columns[col] || {};
        const options = column.options || {};
        if (operator === undefined) operator = (this.searching.columns[col] || {}).operator; // (else: a search made)
        const typed = { integer: 'number', decimal: 'number', date: 'date', datetime: 'datetime', time: 'time', select: 'select' };
        if (column.search_ui == 'file') { // by what is searched: the name, the size, the type
          if ([ 'file_name_contains', 'file_name_equals' ].includes(operator)) return 'text';
          if ([ 'file_size_gt', 'file_size_lt', 'file_size_between' ].includes(operator)) return 'number';
          if ([ 'file_type_is', 'file_type_is_not' ].includes(operator)) return 'select';
          return 'none';
        }
        if (column.search_ui == 'count') return [ 'between', 'eq', 'gt', 'gte', 'lt', 'lte' ].includes(operator) ? 'number' : 'text'; // (how many; or their names)
        if (column.search_ui == 'range') return typed[options.range_of] || 'number';
        if (column.search_ui == 'array') return [ 'has_item', 'not_has_item' ].includes(operator) ? (typed[options.array_of] || 'text') : 'text';
        return column.search_ui;
      },
      // a select's choices as [ value, label ] (options.select: an object or pairs)
      search_choices: function(col) {
        if (this.scaffold.config.columns[col].search_ui == 'file') return Object.entries(FILE_TYPES).map(([ kind, label ]) => [ kind, this.$i18n.translate('scaffold', 'search.file_types.' + kind, label) ]);
        const select = (this.scaffold.config.columns[col].options || {}).select || {};
        return Array.isArray(select) ? select : Object.entries(select);
      },
      search_operators: function(col) {
        var operators = [];
        const ui = this.scaffold.config.columns[col].search_ui;
        if (this.scaffold.config.columns[col].search_any) { // any (no condition: the default), none, has one; or which (Audits' API: any, none, an endpoint)
          const t = (key, fallback) => this.$i18n.translate('scaffold', 'search.' + key, fallback);
          operators.push({ value: '', label: t('any', 'Any') });
          operators.push({ value: 'is_null', label: t('none', 'None') });
          operators.push({ value: 'is_not_null', label: t('has_value', 'Has a value') });
          for (const op of [ 'contains', 'not_contains', 'begins_with', 'ends_with', 'equals' ]) operators.push({ value: op, label: t(op, op) });
          return operators;
        }
        if (ui == 'file') { // any (no condition: the default), has a file, or none; its name, size, type
          const t = (key, fallback) => this.$i18n.translate('scaffold', 'search.' + key, fallback);
          // (first, so the default: "has a file" was, and needing no value it
          // applied to every advanced search, a column never touched: Users'
          // Picture, disabled users found by Enabled = false: none had one)
          operators.push({ value: '', label: t('file_any', 'Any') });
          operators.push({ value: 'is_not_null', label: t('has_file', 'Has a file') });
          operators.push({ value: 'is_null', label: t('no_file', 'No file') });
          operators.push({ value: 'file_name_contains', label: t('file_name_contains', 'Name contains') });
          operators.push({ value: 'file_name_equals', label: t('file_name_equals', 'Name is') });
          operators.push({ value: 'file_type_is', label: t('file_type_is', 'Type is') });
          operators.push({ value: 'file_type_is_not', label: t('file_type_is_not', 'Type is not') });
          operators.push({ value: 'file_size_gt', label: t('file_size_gt', 'Larger than') });
          operators.push({ value: 'file_size_lt', label: t('file_size_lt', 'Smaller than') });
          operators.push({ value: 'file_size_between', label: t('file_size_between', 'Size between') });
          return operators;
        } else if (ui == 'count') { // a to-many column: how many (a number), and their names when it has them (text)
          const t = (key, fallback) => this.$i18n.translate('scaffold', 'search.' + key, fallback);
          operators.push({ value: 'eq', label: t('count_eq', 'Count =') });
          operators.push({ value: 'gt', label: t('count_gt', 'Count >') });
          operators.push({ value: 'gte', label: t('count_gte', 'Count >=') });
          operators.push({ value: 'lt', label: t('count_lt', 'Count <') });
          operators.push({ value: 'lte', label: t('count_lte', 'Count <=') });
          operators.push({ value: 'between', label: t('count_between', 'Count between') });
          if (this.scaffold.config.columns[col].search_names) {
            operators.push({ value: 'contains', label: t('contains', 'Contains') });
            operators.push({ value: 'not_contains', label: t('not_contains', 'Not contains') });
            operators.push({ value: 'begins_with', label: t('begins_with', 'Begins with') });
            operators.push({ value: 'ends_with', label: t('ends_with', 'Ends with') });
            operators.push({ value: 'equals', label: t('equals', 'Equals') });
          }
          operators.push({ value: 'is_null', label: t('count_none', 'None') });
          operators.push({ value: 'is_not_null', label: t('count_any', 'Any') });
          return operators;
        } else if (ui == 'range') { // a value in it, a span it overlaps
          operators.push({ value: 'range_contains', label: this.$i18n.translate('scaffold', 'search.range_contains', 'Contains') });
          operators.push({ value: 'range_overlaps', label: this.$i18n.translate('scaffold', 'search.range_overlaps', 'Overlaps') });
        } else if (ui == 'array') { // an item; or its items as text
          operators.push({ value: 'has_item', label: this.$i18n.translate('scaffold', 'search.has_item', 'Has item') });
          operators.push({ value: 'not_has_item', label: this.$i18n.translate('scaffold', 'search.not_has_item', 'Has no item') });
          operators.push({ value: 'contains', label: this.$i18n.translate('scaffold', 'search.contains', 'Contains') });
          operators.push({ value: 'not_contains', label: this.$i18n.translate('scaffold', 'search.not_contains', 'Not contains') });
        } else if (['checkbox', 'select'].indexOf(this.scaffold.config.columns[col].search_ui) >= 0) {
          operators.push({ value: 'equals', label: this.$i18n.translate('scaffold', 'search.equals', 'Equals') });
          operators.push({ value: 'not_equals', label: this.$i18n.translate('scaffold', 'search.not_equals', 'Not equals') });
        } else if (['number', 'date', 'datetime', 'duration', 'time'].indexOf(this.scaffold.config.columns[col].search_ui) >= 0) {
          operators.push({ value: 'between', label: this.$i18n.translate('scaffold', 'search.between', 'Between') });
          operators.push({ value: 'eq', label: this.$i18n.translate('scaffold', 'search.eq', '=') });
          operators.push({ value: 'gt', label: this.$i18n.translate('scaffold', 'search.gt', '>') });
          operators.push({ value: 'gte', label: this.$i18n.translate('scaffold', 'search.gte', '>=') });
          operators.push({ value: 'lt', label: this.$i18n.translate('scaffold', 'search.lt', '<') });
          operators.push({ value: 'lte', label: this.$i18n.translate('scaffold', 'search.lte', '<=') });
        } else {
          operators.push({ value: 'contains', label: this.$i18n.translate('scaffold', 'search.contains', 'Contains') });
          operators.push({ value: 'not_contains', label: this.$i18n.translate('scaffold', 'search.not_contains', 'Not contains') });
          operators.push({ value: 'begins_with', label: this.$i18n.translate('scaffold', 'search.begins_with', 'Begins with') });
          operators.push({ value: 'ends_with', label: this.$i18n.translate('scaffold', 'search.ends_with', 'Ends with') });
          operators.push({ value: 'equals', label: this.$i18n.translate('scaffold', 'search.equals', 'Equals') });
        }
        if (!this.scaffold.config.columns[col].required) {
          operators.push({ value: 'is_null', label: this.$i18n.translate('scaffold', 'search.is_null', 'Is null') });
          operators.push({ value: 'is_not_null', label: this.$i18n.translate('scaffold', 'search.is_not_null', 'Is not null') });
        }
        return operators;
      },
      // a file size's unit (B, KB, MB, GB), for the size operators
      search_unit: function(col) {
        return this.scaffold.config.columns[col].search_ui == 'file' && this.search_kind(col) == 'number';
      },
      // another operator of a file column searches something else (a name, a
      // size, a type), of a to-many one a count or names: its values start over
      search_operator_changed: function(col) {
        const column = this.scaffold.config.columns[col];
        if ([ 'file', 'count' ].indexOf(column.search_ui) < 0 && !(column.search_any && [ '', 'is_null', 'is_not_null' ].includes(this.searching.columns[col].operator))) return;
        const condition = this.searching.columns[col];
        condition.value1 = '';
        condition.value2 = '';
      },
      // A form's execjs snippet (vs_config create/update: execjs), run with
      // this component as `this` (new Function, not eval: no reach into the
      // caller's variables, and bundlers build it without warnings)
      run_execjs: function(code) {
        new Function(code).call(this);
      },
      search_reset: function(refresh, e) {
        let operators = {};
        let search_columns = {};
        for (let col of this.scaffold.config.search.columns) {
          operators[col] = this.search_operators(col);
          search_columns[col] = { operator: operators[col][0].value, value1: '', value2: '', unit: 'MB' };
        }
        for (let col of this.scaffold.config.search.optional_columns) {
          operators[col] = this.search_operators(col);
          search_columns[col] = { operator: operators[col][0].value, value1: '', value2: '', unit: 'MB' };
        }
        this.searching.columns = search_columns;
        this.searching.operators = operators;
        this.searching.optional = false;
        if (refresh) this.search(e);
      },
      search_text_reset: function(refresh, e) {
        this.searching.text = '';
        if (refresh) this.search(e);
      },
      sort: function(col, e, multi_touch) {
        this.$util.clear_selection();
        if (multi_touch && e.touches.length <= 1) return;
        var sorting = {};
        if (e.shiftKey || multi_touch) {
          for (var key in this.scaffold.sorting) sorting[key] = this.scaffold.sorting[key];
          var order = this.scaffold.sorting['_order_'] || [];
          if (order.indexOf(col) < 0) order.push(col);
          sorting['_order_'] = order;
        } else sorting['_order_'] = [ col ];
        var sort_orders = this.scaffold.config.columns[col].sortable ? ['sort-down', 'sort-up'] : ['long-arrow-alt-down', 'long-arrow-alt-up'];
        if (typeof(this.sorting[col]) == 'undefined') this.sorting[col] = 0;
        sorting[col] = sort_orders[this.sorting[col]++];
        if (this.sorting[col] > sort_orders.length) this.sorting[col] = 0;
        if (!sorting[col]) {
          var index = sorting['_order_'].indexOf(col);
          if (index >= 0) sorting['_order_'].splice(index, 1);
        }
        this.scaffold.sorting = sorting;
        if (!this.scaffold.config.columns[col].sortable) return;
        this.sort_request(e);
      },
      text_length: function(data) {
        if (!data) return 0;
        const text = [ data.html, data.link, data.value ].find((v) => typeof v === 'string');
        return text ? text.replace(/<[^>]*>/g, '').length : 0;
      },
      // sorts by one column in the given direction (the phone sort bar)
      sort_by: function(col, direction, e) {
        if (!col) return;
        const sorting = { '_order_': [ col ] };
        sorting[col] = direction;
        this.scaffold.sorting = sorting;
        this.sorting = {};
        this.sorting[col] = direction == 'sort-down' ? 1 : 2;
        this.sort_request(e);
      },
      // The sort menu ("Sort by" on phones, "Sort..." in the list's menu):
      // several columns, each A-Z or Z-A, in order. Tapping a column cycles
      // it A-Z, Z-A, off; the arrows move it up or down the order. The list
      // re-sorts at each change and the menu stays open.
      sort_contextmenu: function(e) {
        this.$util.clear_selection();
        this.contextmenu.show(e.clientX, e.clientY, this.sort_menu_items(), null, null);
      },
      sort_menu_items: function() {
        const t = (key, fallback) => this.$i18n.translate('scaffold', key, fallback);
        const columns = this.scaffold.config.columns;
        const keys = this.sort_keys;
        // shown at once, then again from the server's answer (no keys: the
        // screen's default order, which the server sends back)
        const redraw = () => { if (this.contextmenu.visible && this.contextmenu.items[0] && this.contextmenu.items[0].sort_menu) this.contextmenu.items = this.sort_menu_items(); };
        const apply = (list) => () => { this.set_sort_keys(list).then(redraw); redraw(); };
        // the screen's default order (nothing chosen, or every column turned
        // off): marked as such, and replaced by the first column chosen
        const defaulted = !!(this.scaffold.sorting || {})._default_;
        const direction = (dir) => (dir == 'sort-up' ? 'Z-A' : 'A-Z') + (defaulted ? ', ' + t('sorting.default_note', 'default') : '');
        const items = [ { header: t('sorting.label', 'Sort'), background: '#666', sort_menu: true } ];
        items.push({ label: t('sorting.default', 'Default sorting'), icon: 'fa-undo', disabled: keys.length == 0 || defaulted, keep_open: true, perform: apply([]) });
        items.push({ divider: true });
        keys.forEach(([ col, dir ], i) => {
          const others = keys.filter((_, j) => j != i);
          const swap = (j) => { const list = keys.slice(); [ list[i], list[j] ] = [ list[j], list[i] ]; return list; };
          items.push({
            label: columns[col].label + ' (' + direction(dir) + ')',
            badge: i + 1,
            icon: dir == 'sort-up' ? 'fa-caret-up' : 'fa-caret-down', // as the column headers show it
            keep_open: true,
            // A-Z, Z-A, off; a default column only flips (off would be the default again)
            perform: apply(dir == 'sort-down' || defaulted ? keys.map((k, j) => j == i ? [ col, dir == 'sort-down' ? 'sort-up' : 'sort-down' ] : k) : others),
            buttons: [
              { icon: 'fa-arrow-up', title: t('sorting.move_up', 'Move up'), disabled: i == 0, perform: apply(i > 0 ? swap(i - 1) : keys) },
              { icon: 'fa-arrow-down', title: t('sorting.move_down', 'Move down'), disabled: i == keys.length - 1, perform: apply(i < keys.length - 1 ? swap(i + 1) : keys) }
            ]
          });
        });
        const unsorted = this.sortable_columns.filter((col) => !keys.some(([ c ]) => c == col));
        if (keys.length > 0 && unsorted.length > 0) items.push({ divider: true });
        for (const col of unsorted) {
          items.push({ label: columns[col].label, icon: 'fa-sort', keep_open: true, perform: apply((defaulted ? [] : keys).concat([ [ col, 'sort-down' ] ])) });
        }
        return items;
      },
      set_sort_keys: function(keys) {
        const sorting = { '_order_': keys.map(([ col ]) => col) };
        this.sorting = {};
        for (const [ col, dir ] of keys) {
          sorting[col] = dir;
          this.sorting[col] = dir == 'sort-down' ? 1 : 2; // where a header click cycles on from
        }
        this.scaffold.sorting = sorting;
        return this.sort_request();
      },
      sort_request: function(e) {
        this.$http.indicator = e;
        return this.$http({
          url: this.scaffold.config.route_path,
          headers: { 'vs-id': this.vsid },
          params: {
            '_nesting_': this.scaffold.nesting,
            '_pagination_': { page: this.scaffold.pagination.page, size: this.scaffold.pagination.size },
            '_searching_': this.scaffold.searching,
            '_sorting_': this.scaffold.sorting
          }
        }).catch((error) => {
        });
      },
      sort_css_class: function(col) {
        if (this.scaffold.config.columns[col].sortable == null) return;
        let css_class = 'fa-';
        if (this.scaffold.sorting[col]) {
          let direction = this.scaffold.sorting[col];
          if (this.scaffold.config.columns[col].reverse_sort_sign) {
            if (direction == 'sort-up') direction = 'sort-down';
            else direction = 'sort-up';
          }
          css_class = css_class + direction;
        } else css_class = css_class + (this.scaffold.config.columns[col].sortable ? 'sort' : 'arrows-alt-v');
        if (this.scaffold.sorting[col] && this.scaffold.sorting[col].indexOf('arrow') > 0) return css_class;
        if (this.scaffold.sorting['_default_'] || !this.scaffold.sorting[col]) css_class += ' vs-dimmed';
        return css_class;
      },
      swipe_touchstart: function(e) {
        if (e.touches.length <= 1) return;
        this.swipe = { timestamp: new Date(), target: e.target, startX: e.touches[0].screenX, startY: e.touches[0].screenY }
        e.preventDefault();
      },
      swipe_touchmove: function(e) {
        if (e.touches.length <= 1) return;
        this.swipe.stopX = e.touches[0].screenX;
        this.swipe.stopY = e.touches[0].screenY;
        e.preventDefault();
      },
      swipe_touchend: function(e) {
        if (!this.swipe.stopX) return;
        var deltaX = this.swipe.stopX - this.swipe.startX;
        var deltaY = this.swipe.stopY - this.swipe.startY;
        if (Math.abs(deltaX) > Math.abs(deltaY)) {
          e.preventDefault();
          e.stopPropagation();
          if (deltaX < -20) {
            if (this.scaffold.pagination.page == 1) return;
            this.goto(this.scaffold.pagination.page - 1);
          } else if (deltaX > 20) {
            if (this.scaffold.pagination.total / this.scaffold.pagination.size <= this.scaffold.pagination.page) return;
            this.goto(this.scaffold.pagination.page + 1);
          }
        }
        this.swipe = {};
        e.preventDefault();
      },
      tooltip_start: function(tt, e) {
        if (this.tooltip.visible || this.tooltip.fetch) return;
        this.tooltip.fetch = true;
        if (tt) this.tooltip.timer = setTimeout(() => {
          if (!this.tooltip.fetch) return;
          if (tt.url) {
            if (this.$tooltips[tt.url]) this.tooltip_show(this.$tooltips[tt.url], e);
            else {
              this.$http.indicator = e;
              this.$http(tt.url).then((result) => {
                this.$tooltips[tt.url] = result.data;
                if (this.tooltip.fetch) this.tooltip_show(result.data, e);
              }).catch((error) => {});
            }
          }
        }, 250);
      },
      tooltip_stop: function(e) {
        clearTimeout(this.tooltip.timer);
        this.tooltip.fetch = false;
        this.tooltip.text = null;
        this.tooltip.components = null;
        this.tooltip.visible = false;
      },
      tooltip_show: function(data, e) {
        if (data.components) this.tooltip.components = data.components;
        else if (data.text) this.tooltip.text = data.text;
        this.tooltip.x = e.clientX;
        this.tooltip.y = e.clientY;
        this.tooltip.visible = true;
      }
    },
  }
</script>
<style>
.vs-view {
  padding: 5px;
  position: relative;
  cursor: alias;
}
.vs-table-container {
  margin-top: 1px;
  overflow-x: auto;
}
.vs-table-container .vs-table-container {
  overflow-x: unset;
}
.vs-view .vs-even {
  background-color: var(--vs-theme-panel-even);
}
.vs-view .vs-odd {
  background-color: var(--vs-theme-panel-odd);
}
.vs-nesting > div {
  position: relative;
}
.vs-pagination {
  user-select: none;
}
.vs-pagination-bottom {
  margin-right: 1em;
}
.vs-controls {
  display: flex;
  justify-content: space-between;
  margin-bottom: 1px;
}
/* the search, and the selection count to its right, centred on the
   search box's height (the field's own bottom margin, Bulma's for a field
   not last in its box, taken off: it pushed the row down) */
.vs-controls-search {
  display: flex;
  align-items: center;
}
.vs-controls > .vs-controls-search > .field.has-addons {
  margin-bottom: 0;
}
.vs-selection-count {
  margin-left: 1em;
  font-size: 1.125rem;
  font-weight: bold;
  line-height: 1;
  white-space: nowrap;
}
.vs-table-header > div:last-child {
  border-bottom: 1px solid #ccc;
}
.vs-search,
.vs-recyclebin {
  border: 1px solid #ccc;
  border-bottom: none;
  cursor: default;
}
.vs-search_operator {
  width: 9em !important;
}
.vs-footer {
  display: flex;
  align-items: center;
  justify-content: flex-start;
}
.vs-panel {
  cursor: default;
  padding-top: 1rem;
  padding-bottom: 2rem;
}
.vs-panel .field-body > span {
  padding-top: 0.375em;
}
@media screen and (min-width: 769px) {
  .vs-panel {
    padding-left: 1rem;
    padding-right: 1rem;
  }
}
@media screen and (max-width: 768px) {
  .vs-table-container {
  }
  .vs-panel {
  }
}
.vs-table-container > table {
  border-collapse: separate;
  border-spacing: 0;
  margin-bottom: 0.25em;
  width: 100%;
}
.vs-search .control {
  width: 15em;
}
.vs-deleted td {
  opacity: 0.45;
  text-decoration: line-through;
}
.vs-changes-pending {
  cursor: pointer;
  margin-left: 0.75em;
  vertical-align: middle;
}
.vs-highlight {
  outline: 1px dashed #000;
  outline-offset: -1px;
}
.vs-highlight-light {
  outline: 1px dashed #eee;
  outline-offset: -1px;
}
.vs-table-container > table > tbody > tr {
  background-color: #fcfcfc;
}
.vs-table-container > table > tbody > tr.vs-marked,
.vs-even > .vs-table-container > table > tbody > tr.vs-marked,
.vs-odd > .vs-table-container > table > tbody > tr.vs-marked {
  background-color: #ececec;
}
.vs-table-container > table > tbody > tr:nth-child(odd) {
  background-color: var(--vs-theme-row);
}
.vs-table-container > table > tbody > tr.vs-marked:nth-child(odd) {
  background-color: var(--vs-theme-row-marked);
}
.vs-even > .vs-table-container > table > tbody > tr:nth-child(odd) {
  background-color: var(--vs-theme-nested-even);
}
.vs-even > .vs-table-container > table > tbody > tr.vs-marked:nth-child(odd) {
  background-color: var(--vs-theme-nested-even-marked);
}
.vs-odd > .vs-table-container > table > tbody > tr:nth-child(odd) {
  background-color: var(--vs-theme-nested-odd);
}
.vs-odd > .vs-table-container > table > tbody > tr.vs-marked:nth-child(odd) {
  background-color: var(--vs-theme-nested-odd-marked);
}
.vs-header {
  display: flex;
  align-items: center;
}
.vs-view > .vs-header > h2,
.vs-view > .vs-list-top > .vs-header > h2 {
  margin: 0 0 0.25em 0;
}
th .vs-dimmed {
  color: #888;
}
th.vs-mark, th.vs-sortable {
  cursor: pointer;
}
tr.vs-table-header > th {
  background-color: #444;
  border-left: 1px solid #ccc;
  color: #fff;
  font-weight: normal;
  padding: 3px;
  white-space: nowrap;
  cursor: pointer;
}
.vs-table-container th > div {
  display: flex;
  align-items: center;
  justify-content: space-between;
}
.vs-table-container th > div > label {
  flex: 1;
  margin: 0 2px;
}
tr.vs-table-header th:first-child {
  border-left: 1px solid #666;
}
tr.vs-table-header th:last-child {
  border-right: 1px solid #666;
}
.vs-empty td {
  background-color: #eee;
  text-align: center !important;
}
.vs-table-container > table > tbody > tr > td {
  border: 1px solid #ddd;
  border-width: 0 1px 1px 0;
  cursor: alias;
  padding: 3px;
}
.vs-table-container > table > tbody > tr > td:first-child {
  border-width: 0 1px 1px 1px;
}
td {
  cursor: default;
  vertical-align: middle !important;
}
td.vs-nesting {
  padding: 0 !important;
}
table tr > th.vs-datetime {
  width: 1px;
}
table tr > td.vs-datetime {
  text-align: center;
}
table tr > th.vs-checkbox,
table tr > th.vs-center {
  width: 1px;
  text-align: center;
  white-space: nowrap;
}
table tr > td.vs-checkbox,
table tr > td.vs-center {
  text-align: center;
  white-space: nowrap;
}
.vs-mark {
  width: 1px !important;
  text-align: center !important;
}
.vs-mark input[type=checkbox]:disabled {
  opacity: 0.75;
}
/* in rem: one size everywhere (a button's em is the browser's button font
   size, not the text around it); the pop-out button (.vs-popout) matches */
.vs-close {
  background-color: var(--vs-theme-close);
  border: none;
  cursor: pointer;
  height: 1.65rem;
  width: 1.65rem;
  padding: 0;
  position: absolute;
  top: 0.5rem;
  right: 0.5rem;
  outline: 0;
  display: inline-block;
}
.vs-close:hover {
  background-color: var(--vs-theme-close-hover);
}
.vs-close::before,
.vs-close::after {
  background-color: #fff;
  content: "";
  display: block;
  left: 50%;
  top: 50%;
  position: absolute;
  transform: translateX(-50%) translateY(-50%) rotate(45deg);
  transform-origin: center center;
}
.vs-close::before {
  height: 2px;
  width: 50%;
}
.vs-close::after {
  height: 50%;
  width: 2px;
}
.vs-icon-event,
.vs-icon-event > i {
  color: #4a4a4a;
  cursor: pointer;
  pointer-events: auto !important;
}
.vs-pagination-size {
  border-radius: 0 !important;
}
.vs-sort-disabled {
  pointer-events: none;
  cursor: default;
}
.vs-tight { white-space: nowrap; width: 1px }
/* a picture column (options.image) is as narrow as its pictures and its
   whole heading (label and sort caret) allow; the other columns share the
   rest (tables, not phone cards) */
@media screen and (min-width: 769px) {
  table tr > th.vs-image, table tr > td.vs-image { width: 1px; white-space: nowrap }
  /* the picture in the middle of its cell, across and down */
  table tr > td.vs-image { text-align: center }
  table tr > td.vs-image .vs-output-file-image { display: block; margin: 0 auto }
}
.vs-wrap { word-break: break-all }
.vs-text-width { max-width: 175px }
.vs-tooltip-target { color: teal; cursor: help }
::placeholder {
  opacity: 0.4;
}
</style>
<style>
/* Row and list action buttons (⋮): shown on touch screens and phones, where
   right-click and double-click are not available or not discoverable. */
.vs-actions-button {
  display: none;
  background: none;
  border: none;
  color: #4a4a4a;
  cursor: pointer;
  font-size: 1.1rem;
  line-height: 1;
  padding: 0.5rem 0.75rem;
}
th.vs-row-menu,
td.vs-row-menu {
  display: none;
}
.vs-mobile-bar {
  display: none;
}
@media (hover: none), screen and (max-width: 768px) {
  .vs-header {
    display: flex;
    align-items: center;
  }
  .vs-header > h2.title {
    flex: 1 1 auto;
    margin-bottom: 0.25rem;
  }
  .vs-actions-button {
    display: inline-block;
  }
  /* the pop-out and close buttons line up after the menu button instead of
     sitting over it */
  .vs-header > .vs-popout,
  .vs-header > .vs-close {
    position: relative;
    top: auto;
    right: auto;
    flex: 0 0 auto;
    margin-left: 0.4rem;
  }
  th.vs-row-menu,
  td.vs-row-menu {
    display: table-cell;
    width: 1%;
    padding: 0 !important;
    text-align: center;
    vertical-align: middle;
  }
}

/* Phones: each row is a card (first column as its heading, the others as
   label/value lines); the header becomes a strip of sort chips. */
@media screen and (max-width: 768px) {
  .vs-header > h2.title {
    font-size: 1.4rem;
  }
  .vs-table-container {
    overflow-x: visible;
  }
  .vs-table-container > table,
  .vs-table-container > table > tbody,
  .vs-table-container > table > tbody > tr,
  .vs-table-container > table > tbody > tr > td {
    display: block;
    width: 100%;
  }
  /* the column headers give way to the sort bar */
  .vs-table-container > table > thead {
    display: none;
  }
  .vs-list-top-pinned {
    position: sticky;
    top: 0;
    z-index: 5;
    margin: -5px -5px 0;
    padding: 5px 5px 1px;
    background: var(--vs-list-top-background);
    box-shadow: 0 3px 3px -3px rgba(0, 0, 0, 0.35);
  }
  .vs-mobile-bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 0.5rem;
    margin: 0.35rem 0;
  }
  .vs-mobile-markall {
    display: flex;
    align-items: center;
    gap: 0.5rem;
    font-size: 0.9rem;
    white-space: nowrap;
  }
  .vs-mobile-sort {
    display: flex;
    align-items: center;
    gap: 0.35rem;
    font-size: 0.9rem;
    min-width: 0;
  }
  .vs-sort-menu-link {
    white-space: nowrap;
    text-decoration: underline dotted;
  }
  .vs-sort-menu-link > .fas {
    margin-left: 0.25em;
  }
  .vs-sort-more {
    margin-left: 0.2em;
    font-weight: bold;
  }
  .vs-mobile-sort > span {
    white-space: nowrap;
    color: #7a7a7a;
  }
  .vs-mobile-sort .select select {
    max-width: 9.5rem;
  }
  /* a nested list's name is at its top; no repeat beside the pagination */
  .vs-footer > h2.title {
    display: none;
  }
  /* the search takes the toolbar; pages are turned at the bottom */
  .vs-pagination-top {
    display: none;
  }
  .vs-controls > div:first-child,
  .vs-controls > div:first-child > .field,
  .vs-controls .vs-search-text {
    flex: 1 1 auto;
  }
  /* a card: the first column as heading, then every list column as a
     labelled field in two columns (long values take the full width) */
  .vs-table-container > table > tbody > tr.vs-row {
    position: relative;
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
    column-gap: 0.75rem;
    row-gap: 0.3rem;
    border: 1px solid #ccc;
    border-radius: 6px;
    margin: 0.55rem 0 0.15rem 0.45rem;
    padding: 0.45rem 2.6rem 0.5rem 0.75rem;
    width: auto;
  }
  .vs-table-container > table > tbody > tr.vs-row > td {
    border: none !important;
    display: block;
    line-height: 1.3;
    padding: 0 !important;
    text-align: left !important;
    white-space: normal !important;
    word-break: break-word;
    width: auto;
  }
  .vs-table-container > table > tbody > tr.vs-row > td[data-label]::before {
    content: attr(data-label);
    display: block;
    color: #7a7a7a;
    font-size: 0.75em;
  }
  .vs-table-container > table > tbody > tr.vs-row > td.vs-wide {
    grid-column: 1 / -1;
  }
  /* one line per value: a long one is cut with an ellipsis (Properties shows it whole) */
  .vs-table-container > table > tbody > tr.vs-row > td[data-label] > :is(span, a, div) {
    display: block;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  /* every card has the same fields (uniform cards); an empty one shows a dash */
  .vs-table-container > table > tbody > tr.vs-row > td.vs-blank::after {
    content: "-";
    color: #bbb;
  }
  .vs-table-container > table > tbody > tr.vs-row > td.vs-blank > :is(span, div):empty {
    display: none;
  }
  /* the first column is the card's heading */
  .vs-table-container > table > tbody > tr.vs-row > td.vs-mark + td,
  .vs-table-container > table > tbody > tr.vs-row > td:first-child[data-label] {
    grid-column: 1 / -1;
    font-weight: 600;
    font-size: 1.05em;
  }
  .vs-table-container > table > tbody > tr.vs-row > td.vs-mark + td::before,
  .vs-table-container > table > tbody > tr.vs-row > td:first-child[data-label]::before {
    display: none;
  }
  /* the selection checkbox sits on the card's top-left corner */
  .vs-table-container > table > tbody > tr.vs-row > td.vs-mark {
    position: absolute;
    top: -0.42rem;
    left: -0.55rem;
    z-index: 2;
    line-height: 0;
  }
  .vs-table-container > table > tbody > tr.vs-row > td.vs-mark > input {
    background: #fff;
    margin: 0;
    transform: none; /* the size of "Select all" */
  }
  .vs-table-container .vs-mobile-markall input[type=checkbox] {
    transform: none; /* nested lists' "Select all" too */
  }
  .vs-table-container > table > tbody > tr.vs-row > td.vs-row-menu {
    position: absolute;
    top: 0;
    right: 0;
  }
  .vs-table-container input[type=checkbox] {
    transform: scale(1.3);
  }
  /* forms, details and nested lists opened from a row use the full width */
  .vs-table-container > table > tbody > tr.vs-panel,
  .vs-table-container > table > tbody > tr.vs-scaffold,
  .vs-table-container > table > tbody > tr.vs-empty {
    display: block;
    padding: 0;
  }
  .vs-table-container > table > tbody > tr.vs-panel > td,
  .vs-table-container > table > tbody > tr.vs-scaffold > td {
    display: block;
    padding: 0 !important;
  }
  /* a nested list hangs under the card it was opened from */
  .vs-table-container > table > tbody > tr.vs-row:has(+ tr.vs-scaffold) {
    border-bottom-left-radius: 0;
    margin-bottom: 0;
  }
  /* each nesting level indents by just its 2px rule (and a 1px gap) */
  .vs-table-container > table > tbody > tr.vs-scaffold {
    margin: 0 0 0.5rem 0.45rem;
    padding-left: 0;
    border-left: 2px solid var(--vs-theme-muted);
    width: auto;
  }
  .vs-table-container > table > tbody > tr.vs-scaffold > td > .vs-view {
    padding-left: 0;
    padding-right: 0;
  }
  .vs-table-container > table > tbody > tr.vs-scaffold > td > .vs-view > .vs-list-top > .vs-header,
  .vs-table-container > table > tbody > tr.vs-scaffold > td > .vs-view > .vs-list-top > .vs-controls,
  .vs-table-container > table > tbody > tr.vs-scaffold > td > .vs-view > .vs-list-top > .vs-mobile-bar {
    padding-left: 0.45rem;
  }
  .vs-table-container > table > tbody > tr.vs-scaffold > td > .vs-view > .vs-table-container > table > tbody > tr.vs-row {
    margin-left: 0;
  }
  /* deeper levels: a 1px gap between their bars */
  .vs-table-container > table > tbody > tr.vs-scaffold > td > .vs-view > .vs-table-container > table > tbody > tr.vs-scaffold {
    margin-left: 1px;
  }
  .vs-table-container > table > tbody > tr.vs-empty > td {
    text-align: center !important;
    padding: 0.4rem !important;
  }
}
</style>
